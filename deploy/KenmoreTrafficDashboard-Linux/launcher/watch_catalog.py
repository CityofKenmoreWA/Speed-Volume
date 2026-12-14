"""Rebuild the study list whenever the study data changes.

This replaces the Windows install's "refresh every 5 minutes" scheduled task.
Instead of rebuilding on a clock, it watches the data folder and rebuilds only
when something that matters actually changed:

  * a new study folder appears (the common case),
  * a study's *_Raw.csv, *_Notes.txt or *_Report.xlsx is added, replaced or edited,
  * a study is moved between its year folder, _Incomplete and _Compromised Studies,
  * a study is removed.

How it decides "changed": it takes the same snapshot the catalog itself is built
from - every study folder the app can see, plus that study's fingerprint (newest
mtime + total size of its data files) - and compares it with the last one. So a
rebuild happens exactly when the catalog would come out different, and stray
files elsewhere in the tree (photos, PDFs, Excel lock files) never trigger one.

When it checks:
  * every watch.poll_seconds (always - this is what works on network mounts), and
  * immediately, when inotify reports a change under the data folder (local disks).

Once a change is seen it waits until the snapshot has stopped changing for
watch.settle_seconds, so a study still being copied up is not catalogued half
done. It also rebuilds once at start-up, which covers anything that changed while
it was stopped (and runs every night after the scheduled restart).

The rebuild itself is the app's own scripts/build_catalog.py, which is
incremental: unchanged studies keep their stored numbers, only new or edited ones
are recomputed.

    .venv/bin/python launcher/watch_catalog.py           # run forever (the service)
    .venv/bin/python launcher/watch_catalog.py --once    # one check + rebuild, then exit
"""
from __future__ import annotations

import argparse
import os
import signal
import subprocess
import sys
import threading
import time
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import settings  # noqa: E402

ROOT = settings.ROOT
BUILD_SCRIPT = os.path.join(ROOT, "scripts", "build_catalog.py")
# Shared with the dashboard (app/streamlit_app.py uses the same file) so the two
# never start a rebuild on top of each other.
LOCK = os.path.join(ROOT, "reports", ".catalog_refresh.lock")
LOCK_TAG = "watcher"
# File types whose change can alter the catalog; used only to filter inotify
# noise. The snapshot comparison is what actually decides.
RELEVANT_SUFFIXES = ("_raw.csv", "_notes.txt", "_report.xlsx")
# Filesystems where inotify never hears about changes made by other machines.
NETWORK_FS = {"cifs", "smb3", "smbfs", "nfs", "nfs4", "fuse.sshfs", "fuse.rclone",
              "9p", "fuse.s3fs", "davfs", "fuse.davfs2"}


def log(msg: str) -> None:
    print(f"[{datetime.now():%Y-%m-%d %H:%M:%S}] {msg}", flush=True)


# --------------------------------------------------------------------------- #
# Snapshot of what the catalog is built from
# --------------------------------------------------------------------------- #
def snapshot(base: str):
    """``{study key: (status, fingerprint)}`` for every study, or None if the data
    folder cannot be read right now."""
    from traffic_diag.catalog import _cache_key, fingerprint_all
    from traffic_diag.discovery import find_studies

    if not os.path.isdir(base):
        return None
    try:
        studies = find_studies(base)
    except OSError:
        return None
    prints = fingerprint_all(s.path for s in studies)
    return {_cache_key(s.path): (s.status, prints.get(s.path, "")) for s in studies}


def describe(old, new) -> str:
    """Human summary of what changed between two snapshots."""
    if old is None:
        return f"{len(new)} studies (no earlier snapshot)"
    added = sorted(set(new) - set(old))
    removed = sorted(set(old) - set(new))
    changed = sorted(k for k in set(new) & set(old) if new[k][1] != old[k][1])
    # A study dragged into/out of _Incomplete or _Compromised Studies changes its
    # key (the subfolder is part of it), so pair those up by folder name.
    leaf = lambda k: k.split("/")[-1]
    gone = {leaf(k): k for k in removed}
    moved = [k for k in added if leaf(k) in gone]
    added = [k for k in added if leaf(k) not in gone]
    removed = sorted(set(removed) - {gone[leaf(k)] for k in moved})
    parts = []
    for label, keys in (("new", added), ("changed", changed),
                        ("reclassified", moved), ("removed", removed)):
        if keys:
            sample = ", ".join(k.split("/")[-1] for k in keys[:3])
            more = f" +{len(keys) - 3} more" if len(keys) > 3 else ""
            parts.append(f"{len(keys)} {label} ({sample}{more})")
    return "; ".join(parts) or "no study changes"


# --------------------------------------------------------------------------- #
# Running the rebuild
# --------------------------------------------------------------------------- #
def _other_build_running() -> bool:
    """True if a build_catalog.py started by someone else (the dashboard's forced
    rebuild, or a manual run) is still going. Linux only; elsewhere, False."""
    me = os.getpid()
    try:
        pids = [p for p in os.listdir("/proc") if p.isdigit() and int(p) != me]
    except OSError:
        return False
    for pid in pids:
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as fh:
                if b"build_catalog.py" in fh.read():
                    return True
        except OSError:
            continue
    return False


def _clear_own_lock() -> None:
    try:
        with open(LOCK, encoding="utf-8") as fh:
            if fh.read().startswith(LOCK_TAG):
                os.remove(LOCK)
    except OSError:
        pass


def rebuild(base: str, reason: str) -> int:
    """Run scripts/build_catalog.py. Returns its exit code
    (0 ok · 1 data folder unreachable · 2 could not write the catalog)."""
    waited = 0
    while _other_build_running() and waited < 15 * 60:
        if waited == 0:
            log("another study-list rebuild is running; waiting for it to finish")
        time.sleep(5)
        waited += 5

    log(f"rebuilding study list: {reason}")
    os.makedirs(os.path.dirname(LOCK), exist_ok=True)
    with open(LOCK, "w", encoding="utf-8") as fh:
        fh.write(f"{LOCK_TAG} {os.getpid()} {time.time()}")
    t0 = time.monotonic()
    try:
        rc = subprocess.call([sys.executable, BUILD_SCRIPT, "--base", base], cwd=ROOT)
    finally:
        _clear_own_lock()
    status = {0: "done", 1: "FAILED - data folder unreachable",
              2: "FAILED - could not write the catalog"}.get(rc, f"FAILED (exit {rc})")
    log(f"rebuild {status} in {time.monotonic() - t0:.1f}s")
    return rc


# --------------------------------------------------------------------------- #
# inotify (optional, local disks only)
# --------------------------------------------------------------------------- #
def _fs_type(path: str) -> str:
    """Filesystem type of the mount holding ``path`` (Linux), else ""."""
    try:
        path = os.path.realpath(path)
        best, fstype = "", ""
        with open("/proc/mounts", encoding="utf-8") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) < 3:
                    continue
                mnt = parts[1].replace("\\040", " ")
                if (path == mnt or path.startswith(mnt.rstrip("/") + "/")) and len(mnt) > len(best):
                    best, fstype = mnt, parts[2]
        return fstype
    except OSError:
        return ""


def start_inotify(base: str, wake: threading.Event):
    """Wake the main loop early on relevant file activity. Returns the observer,
    or None if inotify is unavailable here (the poll still covers everything)."""
    fstype = _fs_type(base)
    if fstype in NETWORK_FS:
        log(f"data folder is on a network mount ({fstype}); inotify cannot see changes "
            f"made from other machines there, so relying on the regular check")
        return None
    try:
        from watchdog.events import FileSystemEventHandler
        from watchdog.observers import Observer
    except ImportError:
        log("watchdog is not installed; relying on the regular check")
        return None

    class Handler(FileSystemEventHandler):
        def on_any_event(self, event):
            if event.event_type in ("opened", "closed_no_write"):
                return
            paths = [getattr(event, "src_path", ""), getattr(event, "dest_path", "")]
            if event.is_directory or any(str(p).lower().endswith(RELEVANT_SUFFIXES) for p in paths):
                wake.set()

    try:
        obs = Observer()
        obs.schedule(Handler(), base, recursive=True)
        obs.daemon = True
        obs.start()
        log("inotify: watching the data folder for changes")
        return obs
    except Exception as e:  # e.g. inotify watch limit reached
        log(f"inotify unavailable ({e}); relying on the regular check. To enable it, raise "
            f"fs.inotify.max_user_watches (see README)")
        return None


# --------------------------------------------------------------------------- #
# Main loop
# --------------------------------------------------------------------------- #
def main() -> int:
    ap = argparse.ArgumentParser(description="Rebuild the study list when study data changes.")
    ap.add_argument("--once", action="store_true", help="rebuild once and exit")
    args = ap.parse_args()

    try:
        cfg = settings.load()
    except settings.ConfigError as e:
        log(f"config.yaml: {e}")
        return 3
    settings.apply(cfg)
    sys.path.insert(0, ROOT)
    base = cfg["data_dir"]
    from traffic_diag.catalog import catalog_path

    # A clean stop (systemd, Ctrl+C) must not leave our lock behind.
    def _stop(*_):
        _clear_own_lock()
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, _stop)
    _clear_own_lock()

    poll = cfg["watch"]["poll_seconds"]
    settle = cfg["watch"]["settle_seconds"]
    log(f"watching {base}  (check every {poll}s, settle {settle}s)")
    log(f"study list: {catalog_path(base)}")

    # Start-up rebuild: catches whatever changed while this was not running.
    last = snapshot(base)
    if last is None:
        log(f"data folder not reachable: {base} - will keep checking")
    else:
        rc = rebuild(base, f"start-up, {len(last)} studies on disk")
        if rc != 0:
            last = None          # retry at the next check
    if args.once:
        return 0 if last is not None else 1

    wake = threading.Event()
    observer = start_inotify(base, wake) if cfg["watch"]["use_inotify"] and last is not None else None
    unreachable_logged = last is None

    try:
        while True:
            wake.wait(poll)
            wake.clear()
            cur = snapshot(base)
            if cur is None:
                if not unreachable_logged:
                    log(f"data folder not reachable: {base} - will keep checking")
                    unreachable_logged = True
                continue
            if unreachable_logged:
                log("data folder reachable again")
                unreachable_logged = False
                if observer is None and cfg["watch"]["use_inotify"]:
                    observer = start_inotify(base, wake)

            if cur == last and os.path.exists(catalog_path(base)):
                continue

            # Something changed. Let it settle so a study mid-copy is not caught
            # half-written: wait until two snapshots `settle` seconds apart agree.
            if settle:
                log(f"change seen ({describe(last, cur)}); waiting {settle}s for it to settle")
                while True:
                    time.sleep(settle)
                    nxt = snapshot(base)
                    if nxt is None or nxt == cur:
                        break
                    cur = nxt
                wake.clear()
                if nxt is None:
                    continue

            if rebuild(base, describe(last, cur)) == 0:
                last = cur
    finally:
        if observer is not None:
            observer.stop()


if __name__ == "__main__":
    raise SystemExit(main())
