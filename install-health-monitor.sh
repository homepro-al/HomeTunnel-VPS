#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo 'run as root' >&2; exit 1; }
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
install -d -m 755 /usr/local/lib/hometunnel-v6
if [[ ! "$script_dir/service-health-v6.sh" -ef /usr/local/lib/hometunnel-v6/service-health-v6.sh ]]; then
  install -m 755 "$script_dir/service-health-v6.sh" /usr/local/lib/hometunnel-v6/service-health-v6.sh
fi
cat >/etc/systemd/system/hometunnel-health.service <<'UNIT'
[Unit]
Description=HomeTunnel guarded local service health checks
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/lib/hometunnel-v6/service-health-v6.sh
TimeoutStartSec=15min
UMask=0077
UNIT
cat >/etc/systemd/system/hometunnel-health.timer <<'UNIT'
[Unit]
Description=Periodic HomeTunnel service health checks
[Timer]
OnBootSec=5min
OnUnitInactiveSec=3min
Unit=hometunnel-health.service
[Install]
WantedBy=timers.target
UNIT
# Per-service journal rate limits retain diagnostics without changing global logs.
for unit in hometunnel-v6-tlsmux hometunnel-v6-payloadgate hometunnel-v6-sshws hometunnel-slowdns hysteria1-server hysteria2-server zivpn hometunnel-udp-custom hometunnel-socksip hometunnel-hcr hometunnel-hcr-tls hometunnel-bhttp; do
  systemctl cat "$unit" >/dev/null 2>&1 || continue
  install -d -m 755 "/etc/systemd/system/$unit.service.d"
  printf '[Service]\nLogRateLimitIntervalSec=30s\nLogRateLimitBurst=1000\n' >"/etc/systemd/system/$unit.service.d/70-hometunnel-log-limits.conf"
done
# Only rotate HomeTunnel-owned file logs; never replace system log policies.
install -d -m 755 /etc/logrotate.d
cat >/etc/logrotate.d/hometunnel <<'LOGS'
/var/log/hometunnel/*.log {
    daily
    maxsize 20M
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    su root root
}
LOGS
systemctl daemon-reload
systemctl enable --now hometunnel-health.timer
echo 'HomeTunnel health timer and scoped log limits installed.'
