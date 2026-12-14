# Kenmore Traffic Study Dashboard — Linux server

The same dashboard as the Windows install, packaged for a Linux VPS:

- **No port in the link.** nginx serves it on port 80, so people open `http://<server-ip>`.
  Streamlit itself listens only on `127.0.0.1` and is never reachable directly.
- **Restarts every night at 12 AM** (time and timezone set in `config.yaml`).
- **Rebuilds the study list when the data changes** (new studies, edited `_Raw.csv` /
  `_Notes.txt` / `_Report.xlsx`, studies moved into `_Incomplete` or `_Compromised Studies`,
  studies removed). It does not rebuild on a clock, and other files (photos, PDFs) are ignored.
- **One settings file:** `config.yaml`. The data folder is set there, so nothing points
  at the `V:` drive anymore.

Tested on Ubuntu/Debian. RHEL/Alma/Rocky should also work. Needs systemd and sudo.

## 1. Put the study data on the server

The VPS cannot see `V:`, so copy the study folder (the one with the `2019`, `2020`, …
folders) onto it. For example, from Windows PowerShell (OpenSSH is built into Windows 11):

```powershell
ssh you@SERVER_IP "sudo mkdir -p /srv/kenmore && sudo chown `$USER /srv/kenmore"
scp -r "V:\Public Works\Engineering\TRAFFIC\Traffic Studies\Speed and Volume Studies" you@SERVER_IP:/srv/kenmore/
```

To keep it current, re-sync new studies whenever you like. WinSCP's *Synchronize*
(or `winscp.com /command "synchronize remote ..."` in a Windows scheduled task) uploads
only what changed. The server notices new files by itself and updates the study list.

## 2. Copy this folder to the server and install

Upload `KenmoreTrafficDashboard-Linux.tar.gz`, then on the server:

```bash
sudo mkdir -p /opt && sudo tar -xzf KenmoreTrafficDashboard-Linux.tar.gz -C /opt
cd /opt/KenmoreTrafficDashboard-Linux
nano config.yaml          # set data_dir (and timezone if needed)
sudo ./install.sh
```

The installer prints the link to share. It is safe to run again. It installs Python 3.12+ and
nginx, creates `.venv`, sets up the services, opens port 80 in `ufw`/`firewalld` if one
is active, and waits until the site answers.

> Many VPS providers also have a firewall or security group in their web console. Allow
> **TCP 80** there too, or the link will time out from outside.

## 3. Day to day

| | |
|---|---|
| `sudo ./manage.sh status` | running? next nightly restart? study count, last update |
| `sudo ./manage.sh restart` | apply changes to `data_dir`, `catalog_dir`, `watch`, `figure_dpi` |
| `sudo ./install.sh` | apply changes to `server:` or `schedule:` (port, restart time, timezone, user) |
| `sudo ./manage.sh refresh` | rebuild the study list right now |
| `sudo ./manage.sh logs` | follow `logs/dashboard.log` and `logs/catalog.log` |
| `sudo ./uninstall.sh` | remove services, timer and nginx site (leaves this folder) |

### Changing the data folder

Edit `data_dir` in `config.yaml`, then `sudo ./manage.sh restart`. The watcher rebuilds
the study list from the new folder on start-up. The user the service runs as (see
`manage.sh status`) needs read access to it.

## How the study-list rebuild works

`kenmore-catalog-watcher.service` runs `launcher/watch_catalog.py`. It:

1. rebuilds once at start-up (this also happens after every nightly restart and reboot);
2. every `watch.poll_seconds` (and instantly via inotify when the data is on the
   server's own disk) takes a snapshot of every study folder and its data-file
   fingerprint, which is the same information the study list is built from;
3. if the snapshot differs, waits until it stops changing for `watch.settle_seconds`
   (so a study still uploading is not caught half-copied), then runs
   `scripts/build_catalog.py`. That build is incremental: only new or changed studies are
   recomputed.

The open dashboard picks up the new list on the next click; nobody needs to reload.

If the data folder holds thousands of folders and the log says inotify is unavailable,
raise the limit (the poll still works without it):

```bash
echo fs.inotify.max_user_watches=524288 | sudo tee /etc/sysctl.d/90-kenmore.conf && sudo sysctl --system
```

## What is where

```
config.yaml            settings (the only file to edit)
install.sh             one-time setup / re-apply server+schedule settings
manage.sh              status, restart, logs, refresh
uninstall.sh           remove the services
launcher/              Linux-only glue: settings loader, server start, catalog watcher
app/ traffic_diag/     the dashboard code - synced copies, do not edit here
scripts/build_catalog.py
state/                 study_catalog.csv (created at run time)
logs/                  dashboard.log, catalog.log
```

`app/`, `traffic_diag/`, `scripts/` and `assets/` are copies of the main project. After
changing the code there, refresh this bundle and its archive from the project root:

```
python scripts/package_deploy.py --linux --zip
```

## Note on access

As configured, anyone who can reach the server's IP can use the dashboard and
download reports, with no login. That is the intent; just be aware the study data
becomes public.
