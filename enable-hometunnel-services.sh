#!/usr/bin/env bash
# Enable every HomeTunnel-managed unit that is installed on this VPS.  Existing
# running units are left running; inactive installed units are started.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo 'run as root' >&2; exit 1; }
units='hometunnel-any-payload-dispatcher hometunnel-xray hometunnel-xray-cleanup.timer ssh cron certbot.timer hometunnel-health.timer hometunnel-v6-dropbear hometunnel-v6-ssh-backend hometunnel-v6-sshws hometunnel-v6-payloadgate hometunnel-v6-tlsmux hometunnel-hcr hometunnel-hcr-tls hometunnel-bhttp hometunnel-bhttp-alt.socket hometunnel-v6-udp-routing hometunnel-v6-wireguard-nat hometunnel-openvpn-nat hometunnel-openvpn-udp hometunnel-openvpn-tcp hometunnel-openvpn-gateway hometunnel-openvpn-stunnel hometunnel-openvpn-bshield hysteria1-server hysteria2-server wg-quick@wg0 hometunnel-slowdns zivpn hometunnel-badvpn hometunnel-udp-custom hometunnel-socksip-network hometunnel-socksip hometunnel-account-cleanup.timer hometunnel-firewall-migration nginx haproxy'
failed_units=()
runtime_env="${V6_STATE_DIR:-/etc/hometunnel-v6}/runtime.env"
[[ ! -r "$runtime_env" ]] || source "$runtime_env"
cert_file="${V6_CERT_FILE:-${V6_STORED_CERT_FILE:-}}"
units+=' hometunnel-slipstream hometunnel-dns-dispatch'
units+=' hometunnel-bhttp2 hometunnel-bhttp-mux'
units+=' hometunnel-fastdns hometunnel-udpx hometunnel-masterdns'
for unit in $units; do
  if [[ $unit == certbot.timer && "$cert_file" == /etc/hometunnel-v6/self-signed/*/fullchain.pem ]]; then continue; fi
  stopped_unit="$unit"; [[ $stopped_unit == *.service || $stopped_unit == *.socket || $stopped_unit == *.timer ]] || stopped_unit+=.service
  if [[ -f ${V6_STATE_DIR:-/etc/hometunnel-v6}/stopped-services/$stopped_unit ]]; then
    echo "Kept operator-stopped: $unit"; continue
  fi
  if [[ $unit == hometunnel-v6-ssh-backend && ! -s ${V6_STATE_DIR:-/etc/hometunnel-v6}/ssh-capacity.env ]]; then continue; fi
  if systemctl cat "$unit" >/dev/null 2>&1; then
    if ! systemctl enable --now "$unit"; then
      failed_units+=("$unit")
    elif ! systemctl is-enabled --quiet "$unit" || ! systemctl is-active --quiet "$unit"; then
      failed_units+=("$unit")
    fi
  fi
done
if ((${#failed_units[@]})); then
  printf 'Could not enable/start: %s\n' "${failed_units[@]}" >&2
  exit 1
fi
echo 'Installed HomeTunnel services are active and enabled for boot.'
