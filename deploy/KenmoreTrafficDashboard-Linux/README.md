# Kenmore Traffic Study Dashboard — Linux server

> **Setting it up for the first time?** Follow **[SERVER_GUIDE.md](SERVER_GUIDE.md)**: it
> goes step by step from a new VPS to a shareable link, including running 24/7 and
> sending studies to the server with WinSCP. This README is the quick reference.

The same dashboard as the Windows install, packaged for a Linux VPS:

- **No port in the link, and HTTPS.** nginx serves it on the standard web ports, so people open
  `https://<server-ip>` (plain `http://` redirects there). The certificate is a free Let's Encrypt
  certificate for the IP address, renewed automatically.
  Streamlit itself listens only on `127.0.0.1` and is never reachable directly.
- **Restarts every night at 12 AM** (time and timezone set in `config.yaml`).
- **Rebuilds the study list when the data changes** (new studies, edited `_Raw.csv` /
  `_Notes.txt` / `_Report.xlsx`, studies moved into `_Incomplete` or `_Compromised Studies`,
  studies removed). It does not rebuild on a clock, and other files (photos, PDFs) are ignored.
- **One settings file:** `config.yaml`. The data folder is set there, so nothing points
  at the `V:` drive anymore.

**Requirements:** a Linux VPS with systemd and sudo. The installer handles Ubuntu/Debian
(apt) and RHEL/Alma/Rocky (dnf/yum). It needs Python 3.12 or newer and installs one when
the system's is older (e.g. Ubuntu 22.04). The watcher and dashboard are tested; the
install scripts have not yet been run on a real server, so check the output of the
first install.

## 1. Put the study data on the server

The VPS cannot see `V:`, so copy the study folder (the one with the `2019`, `2020`, …
folders) onto it. For example, from Windows PowerShell (OpenSSH is built into Windows 11):

```powershell
ssh -t you@SERVER_IP "sudo mkdir -p /srv/kenmore && sudo chown `$USER /srv/kenmore"
scp -r "V:\Public Works\Engineering\TRAFFIC\Traffic Studies\Speed and Volume Studies" you@SERVER_IP:/srv/kenmore/
```

That lands at `/srv/kenmore/Speed and Volume Studies`, which is the default `data_dir`.

Only the files the dashboard reads are needed. In WinSCP, set the upload's file mask to
`*_Raw.csv; *_Notes.txt; *_Report.xlsx; *_Loc*.*; *_Map*.* | __vers__/` (SERVER_GUIDE.md, step 3).

To keep it current, `windows-sync/sync_to_server.bat` uploads new and changed studies
from the share, and can run every 30 minutes as a Windows scheduled task
(SERVER_GUIDE.md, step 7). The server notices new files by itself and updates the
study list.

## 2. Put the app on the server and install

Pick **one** of these.

### A. From the archive (simplest)

Upload `deploy/KenmoreTrafficDashboard-Linux.tar.gz`, then on the server:

```bash
sudo tar -xzf KenmoreTrafficDashboard-Linux.tar.gz -C /opt
cd /opt/KenmoreTrafficDashboard-Linux
sudo nano config.yaml          # set data_dir (and timezone if needed)
sudo ./install.sh
```

### B. From git

The app code (`app/`, `traffic_diag/`, …) is not stored in git inside this folder (it's a
synced copy, see [What is where](#what-is-where)). Sync it after cloning. Clone and install
as your **normal user** (not root), so that `git pull` keeps working later. The repository
is the City's, so the clone asks for your GitHub login if it is private.

```bash
sudo mkdir -p /opt/kenmore && sudo chown $USER /opt/kenmore
git clone -b deploy/linux-server https://github.com/CityofKenmoreWA/Speed-Volume.git /opt/kenmore/Speed-Volume
cd /opt/kenmore/Speed-Volume
python3 scripts/package_deploy.py --linux          # copies the app code into the bundle
cd deploy/KenmoreTrafficDashboard-Linux
nano config.yaml
sudo ./install.sh
```

### What the installer does

It prints the link to share when done, and it is safe to run again. It:

- installs Python 3.12+ and nginx, creates `.venv` and installs the pinned libraries;
- creates and starts three systemd units (they also start at boot):
  - `kenmore-dashboard.service`: the dashboard, restarted automatically if it stops
  - `kenmore-catalog-watcher.service`: rebuilds the study list when data changes
  - `kenmore-nightly-restart.timer`: restarts both at `schedule.restart_time`
- points nginx at the dashboard on `server.public_port` (80), replacing nginx's
  "Welcome to nginx" page;
- opens that port in `ufw`/`firewalld` if one is active;
- runs everything as the user who ran `sudo`, or a `kenmore` system user if you are
  logged in as root;
- waits until the site answers.

> Many VPS providers also have a firewall or security group in their web console. Allow
> **TCP 80 and 443** there too, or the link will time out from outside.

## 3. Day to day

| | |
|---|---|
| `./manage.sh status` | running? next nightly restart? study count, last update |
| `sudo ./manage.sh restart` | apply changes to `data_dir`, `catalog_dir`, `watch`, `figure_dpi` |
| `sudo ./install.sh` | apply changes to `server:` or `schedule:` (port, restart time, timezone, user) |
| `sudo ./manage.sh refresh` | rebuild the study list right now |
| `./manage.sh logs` | follow `logs/dashboard.log` and `logs/catalog.log` (Ctrl+C to stop) |
| `./manage.sh check` | validate `config.yaml` and that the data folder is readable |
| `sudo ./uninstall.sh` | remove services, timer and nginx site (leaves this folder) |

### Changing the data folder

Edit `data_dir` in `config.yaml`, then `sudo ./manage.sh restart`. The watcher rebuilds
the study list from the new folder on start-up. The user the service runs as (see
`manage.sh status`) needs read access to it.

### Updating to a new version

On the Windows machine, rebuild the bundle from the project root first:

```
python scripts/package_deploy.py --linux --zip
```

**Archive install:** upload the new `.tar.gz` and extract it over the old folder. Leave
out `config.yaml` so your settings are kept:

```bash
sudo tar -xzf KenmoreTrafficDashboard-Linux.tar.gz -C /opt \
     --exclude='KenmoreTrafficDashboard-Linux/config.yaml'
cd /opt/KenmoreTrafficDashboard-Linux && sudo ./install.sh
```

**Git install:**

```bash
cd /opt/kenmore/Speed-Volume
git pull
python3 scripts/package_deploy.py --linux
cd deploy/KenmoreTrafficDashboard-Linux && sudo ./install.sh
```

`config.yaml` is tracked in git, so if an update also changes it, `git pull` stops and
lists it. Run `git stash`, `git pull`, `git stash pop`, then check the file.

Re-running `install.sh` picks up any new library versions and restarts the services;
the study list and logs are kept.

## Troubleshooting

| What you see | What to do |
|---|---|
| The link times out | Port 80 or 443 is blocked. Allow TCP 80 and 443 in the VPS provider's firewall / security group. |
| Browser says **"Not secure"** / only `http://` works | The certificate could not be fetched. Read `logs/certbot.log`; usually port 80 was blocked or `https.ip_address` is wrong. Fix it and re-run `sudo ./install.sh`. |
| "Welcome to nginx" page | Another nginx site holds port 80. Re-run `sudo ./install.sh` and read its warnings. |
| "502 Bad Gateway" | The dashboard is not running. Check `./manage.sh status` and `./manage.sh logs`. Right after a restart (including the nightly one) this is normal for a few seconds. |
| "Study folder is not reachable" on the page | `data_dir` is wrong or not readable by the service user. Run `./manage.sh check`. |
| A new study does not show up | Check `logs/catalog.log` for "change seen" / "rebuild done". A study folder must sit in a year folder (e.g. `2026/`, or `2026/_Incomplete/`) and hold a `*_Raw.csv` or `*_Report.xlsx`. `sudo ./manage.sh refresh` forces a rebuild. |
| Restart happens at the wrong hour | Set `schedule.timezone` (e.g. `America/Los_Angeles`), then `sudo ./install.sh`. |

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
File names are matched without regard to case, so `_notes.txt` counts the same as
`_Notes.txt`.

If the data folder holds thousands of folders and the log says inotify is unavailable,
raise the limit (the poll still works without it):

```bash
echo fs.inotify.max_user_watches=524288 | sudo tee /etc/sysctl.d/90-kenmore.conf && sudo sysctl --system
```

## What is where

```
config.yaml            settings (the only file to edit)
install.sh             one-time setup / re-apply server+schedule settings
manage.sh              status, restart, logs, refresh, check
uninstall.sh           remove the services
SERVER_GUIDE.md        step-by-step setup from a new VPS
windows-sync/          runs on a Windows PC: uploads new studies to the server (WinSCP)
requirements.txt       pinned Python libraries
launcher/              Linux-only glue: settings loader, server start, catalog watcher
.streamlit/            Streamlit settings (address/port come from config.yaml)
app/ traffic_diag/     the dashboard code - synced copies, do not edit here
scripts/ assets/       catalog builder and logos - synced copies
.venv/                 Python environment (created by install.sh)
state/                 study_catalog.csv (created at run time)
logs/                  dashboard.log, catalog.log
```

`app/`, `traffic_diag/`, `scripts/` and `assets/` are copies of the main project and are
gitignored here. Edit the code in the project itself, then refresh this bundle with
`python scripts/package_deploy.py --linux` (add `--zip` to rebuild the archive too).

## Note on access

As configured, anyone who can reach the server's IP can use the dashboard and
download reports, with no login. That is the intent; just be aware the study data
becomes public.
