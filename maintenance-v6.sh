#!/usr/bin/env bash
# GF-inspired operational helpers.  Each mutation is explicit; this script
# never overwrites service configuration or restores a backup automatically.
set -euo pipefail
state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "HomeTunnel maintenance: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die 'run as root'

monitor() {
  echo '═══ ACTIVE HOMETUNNEL CONNECTIONS ═══'
  echo
  ss -Hntup 2>/dev/null | awk '$5 !~ /127\.0\.0\.1|\[::1\]/ {print}' || true
  echo
  echo 'Pares WireGuard:'
  wg show 2>/dev/null || echo 'WireGuard is not installed or active.'
}
restart() {
  case "${1:-}" in
    xray) units='hometunnel-xray' ;;
    hcr) units='hometunnel-hcr' ;;
    hcrtls) units='hometunnel-hcr-tls' ;;
    fastdns) units='hometunnel-fastdns' ;;
    udpx) units='hometunnel-udpx' ;;
    masterdns) units='hometunnel-masterdns' ;;
    icmp) units='hometunnel-icmp' ;;
    bhttp) bash "$script_dir/restart-bhttp.sh"; return ;;
    ssh) units='nginx haproxy hometunnel-v6-dropbear hometunnel-v6-ssh-backend hometunnel-v6-sshws hometunnel-v6-payloadgate hometunnel-v6-tlsmux hometunnel-hcr hometunnel-hcr-tls hometunnel-bhttp hometunnel-bhttp-alt.socket' ;;
    udp) units='hometunnel-v6-udp-routing hometunnel-slowdns hysteria1-server hysteria2-server zivpn hometunnel-badvpn hometunnel-udp-custom hometunnel-socksip-network hometunnel-socksip' ;;
    openvpn) units='hometunnel-any-payload-dispatcher hometunnel-openvpn-nat hometunnel-openvpn-udp hometunnel-openvpn-tcp hometunnel-openvpn-gateway hometunnel-openvpn-stunnel hometunnel-openvpn-bshield' ;;
    wireguard) units='hometunnel-v6-wireguard-nat wg-quick@wg0' ;;
    all) units='hometunnel-any-payload-dispatcher hometunnel-xray hometunnel-v6-dropbear hometunnel-v6-ssh-backend hometunnel-v6-sshws hometunnel-v6-payloadgate hometunnel-v6-tlsmux hometunnel-hcr hometunnel-hcr-tls hometunnel-bhttp hometunnel-bhttp-alt.socket hometunnel-v6-udp-routing hometunnel-v6-wireguard-nat hometunnel-slowdns hysteria1-server hysteria2-server zivpn hometunnel-badvpn hometunnel-udp-custom hometunnel-socksip-network hometunnel-socksip hometunnel-openvpn-nat hometunnel-openvpn-udp hometunnel-openvpn-tcp hometunnel-openvpn-gateway hometunnel-openvpn-stunnel hometunnel-openvpn-bshield wg-quick@wg0 nginx haproxy' ;;
    *) die 'Uso: maintenance-v6.sh restart {ssh|xray|udp|openvpn|wireguard|hcr|hcrtls|bhttp|fastdns|udpx|masterdns|icmp|all}' ;;
  esac
  if [[ ${1:-} == udp || ${1:-} == all ]]; then units+=' hometunnel-slipstream hometunnel-dns-dispatch hometunnel-masterdns'; fi
  if [[ ${1:-} == udp || ${1:-} == openvpn || ${1:-} == all ]]; then units+=' hometunnel-fastdns hometunnel-udpx'; fi
  for unit in $units; do
    [[ $unit != hometunnel-bhttp-alt.socket ]] || continue
    if [[ $unit == hometunnel-bhttp ]]; then
      if systemctl cat "$unit" >/dev/null 2>&1; then bash "$script_dir/restart-bhttp.sh" || echo 'BHTTP restart failed.' >&2; fi
      continue
    fi
    systemctl cat "$unit" >/dev/null 2>&1 || { printf '%-45s not installed\n' "$unit"; continue; }
    systemctl try-restart "$unit" || printf '%-45s restart failed\n' "$unit"
  done
}
backup() {
  umask 077
  local stamp out partial path
  local -a paths=(etc/hometunnel-v6 etc/ssh etc/systemd/system)
  for path in "${paths[@]}"; do
    [[ -d "/$path" ]] || { printf 'Required backup directory is missing: /%s\n' "$path" >&2; return 1; }
  done
  for path in etc/slowdns etc/hometunnel-app-auth etc/hysteria1 etc/hysteria2 etc/zivpn \
              etc/openvpn etc/wireguard etc/haproxy etc/nginx etc/letsencrypt \
              etc/hometunnel-dns-dispatch var/lib/hometunnel-slipstream-test var/lib/hometunnel-udpx; do
    [[ ! -e "/$path" ]] || paths+=("$path")
  done
  stamp="$(date -u +%Y%m%dT%H%M%SZ)" || return 1
  partial="$(mktemp "/root/hometunnel-backup-$stamp.XXXXXXXX.partial")" || return 1
  out="${partial%.partial}.tgz"
  if ! tar -czf "$partial" -C / -- "${paths[@]}" ||
     ! tar -tzf "$partial" >/dev/null || ! mv -- "$partial" "$out"; then
    rm -f -- "$partial"
    printf 'Backup failed. Check the previous errors.\n' >&2
    return 1
  fi
  printf 'Backup created: %s\n' "$out"
}
cleanup_json() {
  local file="$1" key="$2" script="$3" today value
  [[ -f "$file" ]] || return 0
  today="$(date -u +%F)"
  while IFS= read -r value; do
    [[ -n "$value" ]] && V6_DELETE_EXPIRED_ONLY=1 bash "$script_dir/$script" delete "$value"
  done < <(jq -r --arg today "$today" ".[] | select(.expiresAt < \$today) | .$key" "$file")
}
cleanup() {
  if [[ -s "$state_dir/xray-settings.json" ]]; then bash "$script_dir/xray-accounts.sh" cleanup; fi
  bash "$script_dir/ssh-accounts.sh" cleanup || true
  bash "$script_dir/wireguard-accounts.sh" cleanup || true
  cleanup_json "$state_dir/hysteria1-users.json" name hysteria1-accounts.sh
  cleanup_json "$state_dir/hysteria2-users.json" name hysteria2-accounts.sh
  cleanup_json "$state_dir/zivpn-users.json" password zivpn-accounts.sh
  cleanup_json "$state_dir/openvpn-users.json" name openvpn-accounts.sh
  echo 'Expired HomeTunnel-managed accounts were cleaned up where applicable.'
}
logs() {
  local unit item
  local -a journal_units=()
  case "${1:-}" in
    xray) unit='hometunnel-xray.service' ;;
    ssh) unit='hometunnel-v6-sshws.service hometunnel-v6-payloadgate.service hometunnel-v6-tlsmux.service hometunnel-v6-ssh-backend.service' ;;
    openvpn) unit='hometunnel-any-payload-dispatcher.service hometunnel-openvpn-gateway.service hometunnel-openvpn-stunnel.service hometunnel-openvpn-bshield.service' ;;
    bhttp) unit='hometunnel-bhttp.service hometunnel-bhttp2.service hometunnel-bhttp-mux.service hometunnel-bhttp-alt.socket hometunnel-bhttp-alt.service' ;;
    hcr) unit='hometunnel-hcr.service hometunnel-hcr-tls.service' ;;
    socksip) unit='hometunnel-socksip.service' ;;
    hysteria1) unit='hysteria1-server.service' ;;
    fastdns) unit='hometunnel-fastdns.service' ;;
    udpx) unit='hometunnel-udpx.service' ;;
    masterdns) unit='hometunnel-masterdns.service' ;;
    icmp) unit='hometunnel-icmp.service' ;;
    hysteria2) unit='hysteria2-server.service' ;;
    wireguard) unit='wg-quick@wg0.service' ;;
    zivpn) unit='zivpn.service' ;;
    slowdns) unit='hometunnel-slowdns.service' ;;
    udpcustom) unit='hometunnel-udp-custom.service hometunnel-badvpn.service' ;;
    *) die 'Uso: maintenance-v6.sh logs {ssh|xray|openvpn|hysteria1|hysteria2|wireguard|zivpn|slowdns|udpcustom|socksip|hcr|bhttp}' ;;
  esac
  for item in $unit; do journal_units+=(-u "$item"); done
  journalctl --no-pager -n 100 "${journal_units[@]}"
}
case "${1:-}" in
  monitor) monitor ;;
  restart) restart "${2:-}" ;;
  backup) backup ;;
  cleanup) cleanup ;;
  logs) logs "${2:-}" ;;
  *) die 'Uso: maintenance-v6.sh {monitor|restart GRUPO|backup|cleanup|logs GRUPO}' ;;
esac
