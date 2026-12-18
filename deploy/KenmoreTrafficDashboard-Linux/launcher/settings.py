"""Read config.yaml and turn it into the environment the app expects.

The app itself (traffic_diag, app/streamlit_app.py, scripts/build_catalog.py) is
the same code the Windows install runs, and it is configured by environment
variables: TRAFFIC_DATA_BASE, TRAFFIC_CATALOG_DIR, and so on. This module is the
one place that maps the YAML onto those, so serve.py, watch_catalog.py and the
shell scripts all agree on what the settings mean.

Command line, used by install.sh / manage.sh:

    python launcher/settings.py get server.public_port
    python launcher/settings.py check          # validate, print a summary
"""
from __future__ import annotations

import os
import re
import sys
from typing import Any

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG_PATH = os.environ.get("KENMORE_CONFIG", os.path.join(ROOT, "config.yaml"))

DEFAULTS: dict[str, Any] = {
    "data_dir": "",
    "catalog_dir": "state",
    "server": {"public_port": 80, "app_port": 8501, "run_as": ""},
    "schedule": {"restart_time": "00:00", "timezone": ""},
    "watch": {"use_inotify": True, "poll_seconds": 60, "settle_seconds": 30},
    "https": {"enabled": False, "ip_address": "", "email": ""},
    "figure_dpi": 250,
}


class ConfigError(ValueError):
    pass


def _merge(base: dict, over: dict) -> dict:
    out = dict(base)
    for k, v in (over or {}).items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _merge(out[k], v)
        else:
            out[k] = v
    return out


def _abs(path: str) -> str:
    path = os.path.expandvars(os.path.expanduser(str(path or "").strip()))
    if not path:
        return ""
    return path if os.path.isabs(path) else os.path.normpath(os.path.join(ROOT, path))


def load(path: str = CONFIG_PATH) -> dict:
    """The settings, defaults filled in, paths made absolute, values checked."""
    try:
        with open(path, encoding="utf-8") as fh:
            raw = yaml.safe_load(fh) or {}
    except FileNotFoundError:
        raise ConfigError(f"config file not found: {path}")
    except yaml.YAMLError as e:
        raise ConfigError(f"{path} is not valid YAML: {e}")
    if not isinstance(raw, dict):
        raise ConfigError(f"{path} must be a set of 'key: value' settings")

    cfg = _merge(DEFAULTS, raw)
    cfg["data_dir"] = _abs(cfg["data_dir"])
    cfg["catalog_dir"] = _abs(cfg["catalog_dir"] or "state")
    if not cfg["data_dir"]:
        raise ConfigError("data_dir is empty - set it to the folder holding the <year> folders")

    def _int(section, key, lo, hi):
        try:
            v = int(cfg[section][key])
        except (TypeError, ValueError):
            raise ConfigError(f"{section}.{key} must be a whole number")
        if not lo <= v <= hi:
            raise ConfigError(f"{section}.{key} must be between {lo} and {hi}")
        cfg[section][key] = v

    _int("server", "public_port", 1, 65535)
    _int("server", "app_port", 1024, 65535)
    _int("watch", "poll_seconds", 5, 86400)
    _int("watch", "settle_seconds", 0, 86400)
    if cfg["server"]["public_port"] == cfg["server"]["app_port"]:
        raise ConfigError("server.public_port and server.app_port must differ")

    t = str(cfg["schedule"]["restart_time"] or "").strip()
    m = re.fullmatch(r"([01]?\d|2[0-3]):([0-5]\d)", t)
    if not m:
        raise ConfigError("schedule.restart_time must be HH:MM in 24-hour time, e.g. 00:00")
    cfg["schedule"]["restart_time"] = f"{int(m.group(1)):02d}:{m.group(2)}"
    cfg["schedule"]["timezone"] = str(cfg["schedule"]["timezone"] or "").strip()
    cfg["server"]["run_as"] = str(cfg["server"]["run_as"] or "").strip()
    cfg["watch"]["use_inotify"] = bool(cfg["watch"]["use_inotify"])
    h = cfg["https"]
    h["enabled"] = bool(h["enabled"])
    h["ip_address"] = str(h["ip_address"] or "").strip()
    h["email"] = str(h["email"] or "").strip()
    if h["ip_address"]:
        import ipaddress
        try:
            ipaddress.ip_address(h["ip_address"])
        except ValueError:
            raise ConfigError("https.ip_address must be an IP address like 203.0.113.10 (or blank)")
    if h["email"] and "@" not in h["email"]:
        raise ConfigError("https.email must be an email address (or blank)")
    try:
        cfg["figure_dpi"] = int(cfg["figure_dpi"])
    except (TypeError, ValueError):
        raise ConfigError("figure_dpi must be a whole number")
    return cfg


def app_env(cfg: dict) -> dict:
    """Environment variables for the app and the catalog builder."""
    return {
        "APP_ROOT": ROOT,
        "TRAFFIC_DATA_BASE": cfg["data_dir"],
        "TRAFFIC_CATALOG_DIR": cfg["catalog_dir"],
        # The watcher rebuilds the catalog the moment studies change, so the
        # dashboard's own "rebuild if older than 15 minutes" is switched off.
        "TRAFFIC_CATALOG_MAX_AGE_MIN": "0",
        "TRAFFIC_FIGURE_DPI": str(cfg["figure_dpi"]),
        "MPLCONFIGDIR": os.path.join(ROOT, "cache", "matplotlib"),
        "MPLBACKEND": "Agg",
    }


def apply(cfg: dict) -> dict:
    """Load the settings into os.environ (before traffic_diag is imported) and
    make sure the folders the app writes to exist."""
    env = app_env(cfg)
    os.environ.update(env)
    for d in (cfg["catalog_dir"], os.path.join(ROOT, "reports"),
              os.path.join(ROOT, "logs"), env["MPLCONFIGDIR"]):
        os.makedirs(d, exist_ok=True)
    return env


def _get(cfg: dict, dotted: str):
    cur: Any = cfg
    for part in dotted.split("."):
        if not isinstance(cur, dict) or part not in cur:
            raise ConfigError(f"no such setting: {dotted}")
        cur = cur[part]
    return cur


def main(argv: list[str]) -> int:
    if not argv or argv[0] not in ("get", "check"):
        print(__doc__)
        return 64
    try:
        cfg = load()
    except ConfigError as e:
        print(f"config.yaml: {e}", file=sys.stderr)
        return 3
    if argv[0] == "get":
        if len(argv) != 2:
            print("usage: settings.py get <dotted.key>", file=sys.stderr)
            return 64
        try:
            v = _get(cfg, argv[1])
        except ConfigError as e:
            print(e, file=sys.stderr)
            return 3
        print("true" if v is True else "false" if v is False else v)
        return 0

    # check
    ok = os.path.isdir(cfg["data_dir"])
    years = []
    if ok:
        years = sorted(e.name for e in os.scandir(cfg["data_dir"])
                       if e.is_dir() and re.fullmatch(r"\d{4}", e.name))
    print(f"  config file   {CONFIG_PATH}")
    print(f"  data_dir      {cfg['data_dir']}")
    print(f"                {'reachable' if ok else 'NOT REACHABLE'}"
          + (f", year folders: {', '.join(years) if years else 'NONE FOUND'}" if ok else ""))
    print(f"  catalog_dir   {cfg['catalog_dir']}")
    print(f"  website       port {cfg['server']['public_port']} -> app on 127.0.0.1:{cfg['server']['app_port']}")
    tz = cfg['schedule']['timezone'] or 'server clock'
    h = cfg["https"]
    print(f"  https         {'on' if h['enabled'] else 'off'}"
          + (f", ip {h['ip_address'] or 'auto-detect'}" if h["enabled"] else ""))
    print(f"  restart       daily at {cfg['schedule']['restart_time']} ({tz})")
    w = cfg["watch"]
    print(f"  watcher       inotify {'on' if w['use_inotify'] else 'off'}, check every "
          f"{w['poll_seconds']}s, settle {w['settle_seconds']}s")
    return 0 if ok and years else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
