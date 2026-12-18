#!/usr/bin/env bash
# =============================================================================
#  Kenmore Traffic Study Dashboard - day-to-day control
#
#     sudo ./manage.sh status      is it running? when is the next restart?
#     sudo ./manage.sh restart     restart dashboard + watcher (after editing config.yaml)
#     sudo ./manage.sh stop | start
#     sudo ./manage.sh logs        follow both logs (Ctrl+C to stop)
#     sudo ./manage.sh refresh     rebuild the study list right now
#     sudo ./manage.sh check       validate config.yaml and the data folder
# =============================================================================
set -euo pipefail
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PY="$APP_DIR/.venv/bin/python"
UNITS=(kenmore-dashboard.service kenmore-catalog-watcher.service)

[[ -x "$PY" ]] || { echo "Not installed yet - run:  sudo ./install.sh"; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || { echo "run with sudo:  sudo ./manage.sh $1"; exit 1; }; }
run_as() { systemctl show -p User --value kenmore-dashboard.service 2>/dev/null || true; }

case "${1:-status}" in
  status)
    systemctl --no-pager status "${UNITS[@]}" | grep -E '●|Active:|Main PID' || true
    echo
    systemctl --no-pager list-timers kenmore-nightly-restart.timer kenmore-certbot-renew.timer | head -3
    CERT=/etc/letsencrypt/live/kenmore-dashboard/fullchain.pem
    if [[ -r "$CERT" ]]; then
      echo; echo "  https cert    expires $(openssl x509 -enddate -noout -in "$CERT" | cut -d= -f2)  (renews automatically)"
    fi
    echo
    "$PY" "$APP_DIR/launcher/settings.py" check || true
    CAT="$("$PY" "$APP_DIR/launcher/settings.py" get catalog_dir)/study_catalog.csv"
    if [[ -f "$CAT" ]]; then
      echo "  study list    $(( $(wc -l < "$CAT") - 1 )) studies, updated $(date -r "$CAT" '+%Y-%m-%d %H:%M')"
    else
      echo "  study list    not built yet"
    fi
    ;;
  restart|stop|start)
    need_root "$1"
    systemctl "$1" "${UNITS[@]}"
    echo "$1: ${UNITS[*]}"
    ;;
  logs)
    tail -n 40 -F "$APP_DIR/logs/dashboard.log" "$APP_DIR/logs/catalog.log"
    ;;
  refresh)
    need_root refresh
    U="$(run_as)"; U="${U:-root}"
    runuser -u "$U" -- "$PY" "$APP_DIR/launcher/watch_catalog.py" --once
    ;;
  check)
    "$PY" "$APP_DIR/launcher/settings.py" check
    ;;
  *)
    sed -n '3,11p' "$0"; exit 64 ;;
esac
