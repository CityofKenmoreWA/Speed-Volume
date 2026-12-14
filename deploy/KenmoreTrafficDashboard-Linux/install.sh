#!/usr/bin/env bash
# =============================================================================
#  Kenmore Traffic Study Dashboard - Linux server installer
#
#     sudo ./install.sh
#
#  Safe to re-run: it replaces what it made last time. Re-run it after changing
#  anything under "server" or "schedule" in config.yaml.
#
#  What it sets up:
#    - Python 3.12+ virtual environment in .venv with the pinned libraries
#    - kenmore-dashboard.service         the dashboard, always on, restarts if it stops
#    - kenmore-catalog-watcher.service   rebuilds the study list when study files change
#    - kenmore-nightly-restart.timer     restarts both every night at schedule.restart_time
#    - nginx on server.public_port (80)  so people just open http://<server-ip>
#    - a firewall opening for that port, if ufw or firewalld is active
# =============================================================================
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV="$APP_DIR/.venv"
PY="$VENV/bin/python"
MIN_PY="3.12"

DASH_UNIT=kenmore-dashboard.service
WATCH_UNIT=kenmore-catalog-watcher.service
RESTART_UNIT=kenmore-nightly-restart.service
RESTART_TIMER=kenmore-nightly-restart.timer
NGINX_NAME=kenmore-dashboard

say()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '    \033[32mok\033[0m  %s\n' "$*"; }
warn() { printf '    \033[33mWARNING\033[0m  %s\n' "$*"; }
die()  { printf '\n\033[1;31mERROR:\033[0m %s\n\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run this with sudo:  sudo ./install.sh"
[[ "$APP_DIR" != *" "* ]] || die "the app folder path contains a space ($APP_DIR).
       systemd cannot handle that cleanly. Move the folder, e.g. to /opt/kenmore-dashboard"
command -v systemctl >/dev/null || die "systemd is required (systemctl not found)"
[[ -f "$APP_DIR/config.yaml" ]] || die "config.yaml is missing from $APP_DIR"
[[ -f "$APP_DIR/app/streamlit_app.py" ]] || die "app/streamlit_app.py is missing.
       From the .tar.gz: extract the WHOLE archive.
       From a git clone: the app code is not in git here - run this first, from the repo root:
           python3 scripts/package_deploy.py --linux"

# --------------------------------------------------------------------------- #
say "Installing system packages (Python, nginx)"
# --------------------------------------------------------------------------- #
if command -v apt-get >/dev/null; then
  PKG=apt
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq python3 python3-venv nginx curl ca-certificates >/dev/null
elif command -v dnf >/dev/null; then
  PKG=dnf
  dnf install -y -q python3 nginx curl >/dev/null
elif command -v yum >/dev/null; then
  PKG=yum
  yum install -y -q python3 nginx curl >/dev/null
else
  die "no apt, dnf or yum found - install python${MIN_PY}+ and nginx by hand, then re-run"
fi
ok "python3, nginx, curl"

py_ok() { "$1" -c "import sys, venv; sys.exit(sys.version_info < (${MIN_PY/./, }))" 2>/dev/null; }
find_python() {
  local c
  for c in python3.14 python3.13 python3.12 python3; do
    if command -v "$c" >/dev/null && py_ok "$c"; then command -v "$c"; return 0; fi
  done
  # A Python fetched by uv on an earlier run
  for c in /opt/kenmore-python/*/bin/python3; do
    [[ -x "$c" ]] && py_ok "$c" && { echo "$c"; return 0; }
  done
  return 1
}

if [[ -x "$PY" ]] && py_ok "$PY"; then
  BASE_PY=""          # existing venv is fine
else
  BASE_PY="$(find_python || true)"
  if [[ -z "$BASE_PY" && $PKG == apt ]]; then
    apt-get install -y -qq python3.12 python3.12-venv >/dev/null 2>&1 || true
    BASE_PY="$(find_python || true)"
  fi
  if [[ -z "$BASE_PY" ]]; then
    # Older distro (e.g. Ubuntu 22.04 ships 3.10). Fetch a standalone Python
    # with uv, into /opt/kenmore-python, without touching the system Python.
    say "System Python is older than $MIN_PY; fetching a standalone Python 3.12 with uv"
    export UV_INSTALL_DIR=/opt/kenmore-python/uv UV_PYTHON_INSTALL_DIR=/opt/kenmore-python
    if [[ ! -x /opt/kenmore-python/uv/uv ]]; then
      curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh >/dev/null
    fi
    /opt/kenmore-python/uv/uv python install 3.12 >/dev/null
    BASE_PY="$(find_python || true)"
    [[ -n "$BASE_PY" ]] || die "could not get Python $MIN_PY+. Install it, then re-run."
    chmod -R a+rX /opt/kenmore-python
  fi
fi
[[ $PKG == apt && -n "$BASE_PY" ]] && {
  # Debian/Ubuntu split ensurepip into pythonX.Y-venv
  v="$("$BASE_PY" -c 'import sys; print(f"{sys.version_info[0]}.{sys.version_info[1]}")')"
  apt-get install -y -qq "python${v}-venv" >/dev/null 2>&1 || true
}

# --------------------------------------------------------------------------- #
say "Creating the Python environment (.venv) and installing libraries"
# --------------------------------------------------------------------------- #
if [[ -n "$BASE_PY" ]]; then
  rm -rf "$VENV"
  "$BASE_PY" -m venv "$VENV" || die "could not create the virtual environment with $BASE_PY"
fi
"$PY" -m pip install -q --upgrade pip
"$PY" -m pip install -q -r "$APP_DIR/requirements.txt"
ok "$("$PY" -c 'import sys; print("Python", sys.version.split()[0])'), $("$PY" -m pip list 2>/dev/null | grep -ciE '^(streamlit|pandas|numpy|matplotlib|reportlab|openpyxl|xlsxwriter|jinja2|pyyaml|watchdog) ') libraries"

# --------------------------------------------------------------------------- #
say "Reading config.yaml"
# --------------------------------------------------------------------------- #
cfg() { "$PY" "$APP_DIR/launcher/settings.py" get "$1"; }
cfg data_dir >/dev/null || die "fix config.yaml and re-run"
DATA_DIR="$(cfg data_dir)"
PUBLIC_PORT="$(cfg server.public_port)"
APP_PORT="$(cfg server.app_port)"
RUN_AS="$(cfg server.run_as)"
RESTART_TIME="$(cfg schedule.restart_time)"
TZNAME="$(cfg schedule.timezone)"

if [[ -z "$RUN_AS" ]]; then
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != root ]]; then
    RUN_AS="$SUDO_USER"
  else
    RUN_AS=kenmore      # logged in as root: use a dedicated account, never root
  fi
fi
if ! id "$RUN_AS" >/dev/null 2>&1; then
  [[ "$RUN_AS" == kenmore ]] || die "server.run_as user '$RUN_AS' does not exist"
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin kenmore
  ok "created system user 'kenmore'"
fi
RUN_GROUP="$(id -gn "$RUN_AS")"

mkdir -p "$APP_DIR"/{state,logs,reports,cache}
chown -R "$RUN_AS:$RUN_GROUP" "$APP_DIR"
# The account must be able to reach the folder (e.g. not inside /root).
runuser -u "$RUN_AS" -- test -r "$APP_DIR/config.yaml" \
  || die "user '$RUN_AS' cannot read $APP_DIR (a parent folder blocks it?). Move the folder to /opt/kenmore-dashboard"
ok "runs as user '$RUN_AS'"

if runuser -u "$RUN_AS" -- test -d "$DATA_DIR" -a -r "$DATA_DIR" -a -x "$DATA_DIR"; then
  ok "data folder readable: $DATA_DIR"
else
  warn "data folder NOT readable by '$RUN_AS': $DATA_DIR"
  warn "the dashboard will start and say so; fix data_dir (or permissions), then: sudo ./manage.sh restart"
fi

# --------------------------------------------------------------------------- #
say "Writing systemd services"
# --------------------------------------------------------------------------- #
SYSTEMCTL="$(command -v systemctl)"
common_service() {   # $1 = description, $2 = launcher script, $3 = log file
cat <<EOF
[Unit]
Description=$1
After=network-online.target remote-fs.target
Wants=network-online.target

[Service]
Type=simple
User=$RUN_AS
Group=$RUN_GROUP
WorkingDirectory=$APP_DIR
ExecStart=$PY $APP_DIR/launcher/$2
Restart=always
RestartSec=5
StandardOutput=append:$APP_DIR/logs/$3
StandardError=append:$APP_DIR/logs/$3
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
}
common_service "Kenmore Traffic Study Dashboard" serve.py dashboard.log > "/etc/systemd/system/$DASH_UNIT"
common_service "Kenmore Traffic Study Dashboard - study-list watcher" watch_catalog.py catalog.log > "/etc/systemd/system/$WATCH_UNIT"

cat > "/etc/systemd/system/$RESTART_UNIT" <<EOF
[Unit]
Description=Nightly restart of the Kenmore Traffic Study Dashboard

[Service]
Type=oneshot
ExecStart=$SYSTEMCTL restart $DASH_UNIT $WATCH_UNIT
EOF

ONCAL="*-*-* ${RESTART_TIME}:00"
if [[ -n "$TZNAME" ]]; then
  if [[ ! -e "/usr/share/zoneinfo/$TZNAME" ]]; then
    warn "timezone '$TZNAME' is not known on this server; using the server clock"
  elif systemd-analyze calendar "$ONCAL $TZNAME" >/dev/null 2>&1; then
    ONCAL="$ONCAL $TZNAME"
  else
    warn "this systemd cannot schedule in a named timezone; using the server clock ($(date +%Z))"
  fi
fi
cat > "/etc/systemd/system/$RESTART_TIMER" <<EOF
[Unit]
Description=Restart the Kenmore Traffic Study Dashboard every night

[Timer]
OnCalendar=$ONCAL
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
ok "nightly restart: $ONCAL"

"$SYSTEMCTL" daemon-reload
"$SYSTEMCTL" enable -q "$DASH_UNIT" "$WATCH_UNIT" "$RESTART_TIMER"
"$SYSTEMCTL" restart "$DASH_UNIT" "$WATCH_UNIT"
"$SYSTEMCTL" restart "$RESTART_TIMER"
ok "services enabled and started (they also start at boot)"

# --------------------------------------------------------------------------- #
say "Configuring nginx on port $PUBLIC_PORT"
# --------------------------------------------------------------------------- #
nginx_conf() {   # $1 = "default_server" or ""
cat <<EOF
# Kenmore Traffic Study Dashboard - written by install.sh, re-run it to change.
# Public port $PUBLIC_PORT -> Streamlit on 127.0.0.1:$APP_PORT (never exposed directly).
map \$http_upgrade \$kenmore_connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen $PUBLIC_PORT $1;
    listen [::]:$PUBLIC_PORT $1;
    server_name _;

    client_max_body_size 2m;

    location / {
        proxy_pass http://127.0.0.1:$APP_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        # Streamlit runs over a websocket
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$kenmore_connection_upgrade;
        proxy_read_timeout 86400;
        proxy_send_timeout 86400;
        proxy_buffering off;
    }
}
EOF
}
if [[ -d /etc/nginx/sites-available ]]; then
  NGINX_FILE="/etc/nginx/sites-available/$NGINX_NAME"
  ln -sf "$NGINX_FILE" "/etc/nginx/sites-enabled/$NGINX_NAME"
  # The stock "Welcome to nginx" site also claims the default server on port 80.
  if [[ $PUBLIC_PORT == 80 && -L /etc/nginx/sites-enabled/default ]]; then
    rm -f /etc/nginx/sites-enabled/default
    ok "disabled nginx's stock welcome page (sites-enabled/default)"
  fi
else
  NGINX_FILE="/etc/nginx/conf.d/$NGINX_NAME.conf"
fi
nginx_conf default_server > "$NGINX_FILE"
if ! nginx -t >/dev/null 2>&1; then
  # Another site already holds default_server on this port (e.g. the server block
  # inside /etc/nginx/nginx.conf on RHEL-family systems).
  nginx_conf "" > "$NGINX_FILE"
  nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx configuration test failed (see above)"; }
  warn "another nginx site is the default on port $PUBLIC_PORT, so visiting the bare IP may show"
  warn "that site instead. Remove its 'default_server' (often in /etc/nginx/nginx.conf), then re-run."
fi
if command -v getenforce >/dev/null && [[ "$(getenforce)" == Enforcing ]]; then
  setsebool -P httpd_can_network_connect 1 && ok "SELinux: allowed nginx to reach the app"
fi
"$SYSTEMCTL" enable -q nginx
"$SYSTEMCTL" reload nginx 2>/dev/null || "$SYSTEMCTL" restart nginx
ok "nginx: $NGINX_FILE"

# --------------------------------------------------------------------------- #
say "Firewall"
# --------------------------------------------------------------------------- #
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "$PUBLIC_PORT/tcp" >/dev/null && ok "ufw: opened $PUBLIC_PORT/tcp"
elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd -q --permanent --add-port="$PUBLIC_PORT/tcp" && firewall-cmd -q --reload \
    && ok "firewalld: opened $PUBLIC_PORT/tcp"
else
  ok "no active ufw/firewalld on this server - nothing to open"
fi
echo "    Your VPS provider may ALSO have a firewall / security group in its web"
echo "    console. Port $PUBLIC_PORT (TCP) must be allowed there too."

# --------------------------------------------------------------------------- #
say "Waiting for the dashboard to answer"
# --------------------------------------------------------------------------- #
HOST_URL="http://127.0.0.1"; [[ $PUBLIC_PORT == 80 ]] || HOST_URL="$HOST_URL:$PUBLIC_PORT"
for i in $(seq 1 60); do
  if [[ "$(curl -s --max-time 2 "$HOST_URL/_stcore/health" || true)" == ok ]]; then
    ok "dashboard is up (through nginx)"
    break
  fi
  [[ $i == 60 ]] && { warn "no answer after 60s - check:  sudo ./manage.sh logs"; }
  sleep 1
done

IPS="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | grep -v '^127\.' || true)"
SUFFIX=""; [[ $PUBLIC_PORT == 80 ]] || SUFFIX=":$PUBLIC_PORT"
echo
echo "  ============================================================="
echo "   Done. Share this link:"
for ip in $IPS; do echo "       http://$ip$SUFFIX"; done
echo
echo "   (If your VPS has a separate public IP, it is the one shown in"
echo "    the provider's console - use that one.)"
echo
echo "   Settings:   $APP_DIR/config.yaml"
echo "   Manage:     sudo ./manage.sh status | restart | logs | refresh"
echo "  ============================================================="
