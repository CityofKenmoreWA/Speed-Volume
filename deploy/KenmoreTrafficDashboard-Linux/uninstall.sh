#!/usr/bin/env bash
# Removes the services, the nightly restart and the nginx site that install.sh
# created. Leaves this folder (and your config.yaml, logs and study list) alone.
#
#     sudo ./uninstall.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run with sudo:  sudo ./uninstall.sh"; exit 1; }

UNITS=(kenmore-nightly-restart.timer kenmore-nightly-restart.service
       kenmore-certbot-renew.timer kenmore-certbot-renew.service
       kenmore-catalog-watcher.service kenmore-dashboard.service)
systemctl disable --now "${UNITS[@]}" 2>/dev/null || true
for u in "${UNITS[@]}"; do rm -f "/etc/systemd/system/$u"; done
systemctl daemon-reload

rm -f /etc/nginx/sites-enabled/kenmore-dashboard /etc/nginx/sites-available/kenmore-dashboard \
      /etc/nginx/conf.d/kenmore-dashboard.conf
if [[ -e /etc/nginx/sites-available/default && ! -e /etc/nginx/sites-enabled/default ]]; then
  ln -s /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default
fi
nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true

echo "Removed. The folder itself is untouched; delete it by hand if you no longer need it."
echo "The HTTPS certificate stays in /etc/letsencrypt (no longer renewed); certbot stays in /opt/kenmore-certbot."
echo "A firewall opening for port 80 (ufw/firewalld), if install.sh added one, is left in place."
