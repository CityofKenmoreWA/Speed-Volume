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
"$PY" -m pip install -q -r "$APP_DIR/requirements.txt" -c "$APP_DIR/constraints.txt"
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
HTTPS_ON="$(cfg https.enabled)"
HTTPS_IP="$(cfg https.ip_address)"
HTTPS_EMAIL="$(cfg https.email)"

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
ACME_ROOT=/var/www/kenmore-acme          # Let's Encrypt's proof files are served from here
CERT_NAME=kenmore-dashboard
CERT_DIR=/etc/letsencrypt/live/$CERT_NAME
CERTBOT_VENV=/opt/kenmore-certbot
CERTBOT_VERSION=5.12.1                    # 5.4+ is needed for IP-address certificates via webroot
mkdir -p "$ACME_ROOT"

proxy_location() {
cat <<EOF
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
EOF
}
acme_location() {
cat <<EOF
    # Let's Encrypt checks it controls this IP by fetching a file from here.
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_ROOT;
        default_type text/plain;
    }
EOF
}
nginx_conf() {   # $1 = "default_server" or "";  $2 = "tls" for the HTTPS layout
cat <<EOF
# Kenmore Traffic Study Dashboard - written by install.sh, re-run it to change.
# Streamlit on 127.0.0.1:$APP_PORT is never exposed directly; only nginx is.
map \$http_upgrade \$kenmore_connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen $PUBLIC_PORT $1;
    listen [::]:$PUBLIC_PORT $1;
    server_name _;
    client_max_body_size 2m;
$(acme_location)
EOF
if [[ "${2:-}" == tls ]]; then
cat <<EOF
    # Everything else moves to https://
    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl $1;
    listen [::]:443 ssl $1;
    server_name _;
    client_max_body_size 2m;

    ssl_certificate     $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:kenmore_tls:10m;
    ssl_session_timeout 1d;

$(proxy_location)
}
EOF
else
cat <<EOF
$(proxy_location)
}
EOF
fi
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

DEFAULT_FLAG=default_server
write_nginx() {   # $1 = "" or "tls". Returns non-zero if nginx rejects it.
  nginx_conf "$DEFAULT_FLAG" "${1:-}" > "$NGINX_FILE"
  if ! nginx -t >/dev/null 2>&1 && [[ -n "$DEFAULT_FLAG" ]]; then
    # Another site already holds default_server on this port (e.g. the server
    # block inside /etc/nginx/nginx.conf on RHEL-family systems).
    DEFAULT_FLAG=""
    nginx_conf "" "${1:-}" > "$NGINX_FILE"
    nginx -t >/dev/null 2>&1 || return 1
    warn "another nginx site is the default server, so visiting the bare IP may show"
    warn "that site instead. Remove its 'default_server' (often in /etc/nginx/nginx.conf), then re-run."
  fi
  nginx -t >/dev/null 2>&1
}
reload_nginx() { "$SYSTEMCTL" reload nginx 2>/dev/null || "$SYSTEMCTL" restart nginx; }

# Plain HTTP first: it is what Let's Encrypt validates over, and what the site
# falls back to if HTTPS cannot be set up.
write_nginx "" || { nginx -t; die "nginx configuration test failed (see above)"; }
if command -v getenforce >/dev/null && [[ "$(getenforce)" == Enforcing ]]; then
  setsebool -P httpd_can_network_connect 1 && ok "SELinux: allowed nginx to reach the app"
fi
"$SYSTEMCTL" enable -q nginx
reload_nginx
ok "nginx: $NGINX_FILE"

# --------------------------------------------------------------------------- #
say "Firewall"
# --------------------------------------------------------------------------- #
PORTS=("$PUBLIC_PORT")
[[ $HTTPS_ON == true ]] && PORTS+=(443)
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  for p in "${PORTS[@]}"; do ufw allow "$p/tcp" >/dev/null && ok "ufw: opened $p/tcp"; done
elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  for p in "${PORTS[@]}"; do firewall-cmd -q --permanent --add-port="$p/tcp"; done
  firewall-cmd -q --reload && ok "firewalld: opened ${PORTS[*]} (tcp)"
else
  ok "no active ufw/firewalld on this server - nothing to open"
fi
echo "    Your VPS provider may ALSO have a firewall / security group in its web"
echo "    console. TCP ${PORTS[*]} must be allowed there too."

# --------------------------------------------------------------------------- #
# HTTPS: Let's Encrypt certificate for the server's IP address
# --------------------------------------------------------------------------- #
TLS=no
is_public_ipv4() {
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [[ ! $1 =~ ^(10\.|127\.|0\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]
}
if [[ $HTTPS_ON == true ]]; then
  say "HTTPS (Let's Encrypt certificate for the IP address)"
  if [[ $PUBLIC_PORT != 80 ]]; then
    warn "HTTPS needs server.public_port: 80 (Let's Encrypt validates over port 80); skipping"
  else
    IP="$HTTPS_IP"
    if [[ -z "$IP" ]]; then
      IP="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
    fi
    if ! is_public_ipv4 "$IP"; then
      warn "could not find this server's public IP (got '${IP:-nothing}')."
      warn "set https.ip_address in config.yaml, then re-run. Staying on plain http for now."
    else
      if [[ ! -x "$CERTBOT_VENV/bin/certbot" ]] \
         || [[ "$("$CERTBOT_VENV/bin/certbot" --version 2>&1 | awk '{print $2}')" != "$CERTBOT_VERSION" ]]; then
        rm -rf "$CERTBOT_VENV"
        "$(readlink -f "$VENV/bin/python")" -m venv "$CERTBOT_VENV"
        "$CERTBOT_VENV/bin/pip" install -q --upgrade pip
        "$CERTBOT_VENV/bin/pip" install -q "certbot==$CERTBOT_VERSION"
      fi
      ok "certbot $("$CERTBOT_VENV/bin/certbot" --version 2>&1 | awk '{print $2}')"
      if [[ -n "$HTTPS_EMAIL" ]]; then ACCOUNT=(--email "$HTTPS_EMAIL" --no-eff-email)
      else ACCOUNT=(--register-unsafely-without-email); fi
      # certonly: certbot only fetches the certificate; this script owns the nginx
      # config. Re-runs keep a still-valid certificate rather than fetching anew.
      if "$CERTBOT_VENV/bin/certbot" certonly --non-interactive --agree-tos "${ACCOUNT[@]}" \
           --webroot --webroot-path "$ACME_ROOT" \
           --preferred-profile shortlived --ip-address "$IP" \
           --cert-name "$CERT_NAME" --keep-until-expiring \
           --deploy-hook "$SYSTEMCTL reload nginx" \
           >> "$APP_DIR/logs/certbot.log" 2>&1 \
         && [[ -s "$CERT_DIR/fullchain.pem" ]]; then
        ok "certificate for $IP (expires $(openssl x509 -enddate -noout -in "$CERT_DIR/fullchain.pem" | cut -d= -f2))"
        if write_nginx tls; then
          reload_nginx
          TLS=yes
          ok "nginx now serves https:// (http:// redirects to it)"
        else
          warn "nginx rejected the HTTPS configuration; staying on plain http"
          write_nginx "" && reload_nginx
        fi
      else
        warn "could not get a certificate - see $APP_DIR/logs/certbot.log"
        warn "staying on plain http. Common causes: port 80 blocked at the provider,"
        warn "or the wrong IP (set https.ip_address in config.yaml). Re-run once fixed."
      fi

      # Renewal. IP certificates last ~6 days, so check every 6 hours; certbot
      # only renews when Let's Encrypt says it is time, then reloads nginx.
      cat > /etc/systemd/system/kenmore-certbot-renew.service <<EOF
[Unit]
Description=Renew the Kenmore dashboard's HTTPS certificate

[Service]
Type=oneshot
ExecStart=$CERTBOT_VENV/bin/certbot renew --quiet
StandardOutput=append:$APP_DIR/logs/certbot.log
StandardError=append:$APP_DIR/logs/certbot.log
EOF
      cat > /etc/systemd/system/kenmore-certbot-renew.timer <<EOF
[Unit]
Description=Check the Kenmore dashboard's HTTPS certificate for renewal every 6 hours

[Timer]
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
      "$SYSTEMCTL" daemon-reload
      "$SYSTEMCTL" enable -q --now kenmore-certbot-renew.timer
      ok "automatic renewal: kenmore-certbot-renew.timer (every 6 hours)"
    fi
  fi
else
  # Switched off in config.yaml: stop renewing (the plain-http config is already in place).
  "$SYSTEMCTL" disable -q --now kenmore-certbot-renew.timer 2>/dev/null || true
fi

# --------------------------------------------------------------------------- #
say "Waiting for the dashboard to answer"
# --------------------------------------------------------------------------- #
if [[ $TLS == yes ]]; then HOST_URL="https://127.0.0.1"; CURL_K=-k     # cert names the public IP
else HOST_URL="http://127.0.0.1"; CURL_K=""; [[ $PUBLIC_PORT == 80 ]] || HOST_URL="$HOST_URL:$PUBLIC_PORT"; fi
for i in $(seq 1 60); do
  if [[ "$(curl -s $CURL_K --max-time 2 "$HOST_URL/_stcore/health" || true)" == ok ]]; then
    ok "dashboard is up (through nginx)"
    break
  fi
  [[ $i == 60 ]] && { warn "no answer after 60s - check:  sudo ./manage.sh logs"; }
  sleep 1
done

if [[ $TLS == yes ]]; then
  LINKS="https://$IP"
else
  SUFFIX=""; [[ $PUBLIC_PORT == 80 ]] || SUFFIX=":$PUBLIC_PORT"
  LINKS="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | grep -v '^127\.' | sed "s|^|http://|; s|\$|$SUFFIX|" || true)"
fi
echo
echo "  ============================================================="
echo "   Done. Share this link:"
for l in $LINKS; do echo "       $l"; done
echo
if [[ $TLS != yes ]]; then
  echo "   (If your VPS has a separate public IP, it is the one shown in"
  echo "    the provider's console - use that one.)"
  echo
fi
echo "   Settings:   $APP_DIR/config.yaml"
echo "   Manage:     sudo ./manage.sh status | restart | logs | refresh"
echo "  ============================================================="
