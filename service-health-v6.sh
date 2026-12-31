#!/usr/bin/env bash
# Local checks only: never restart a service because an external site is down.
set -euo pipefail
[[ $EUID -eq 0 ]] || exit 1
state=/var/lib/hometunnel-health
install -d -m 700 "$state"
exec 9>"$state/run.lock"
flock -n 9 || exit 0
now=$(date +%s)
listener_one() {
  local unit="$1" transport="$2" port="$3" sockets group pid
  sockets=$(ss -H -ln"$transport"p "( sport = :$port )") || return 1
  [[ -n $sockets ]] || return 1
  # WireGuard's socket belongs to the kernel rather than a userspace PID.
  [[ $unit != wg-quick@wg0.service ]] || return 0
  group=$(systemctl show "$unit" -p ControlGroup --value)
  [[ -n $group && $group != / ]] || return 1
  while read -r pid; do
    if grep -Fq -- ":$group" "/proc/$pid/cgroup" 2>/dev/null; then return 0; fi
  done < <(grep -oE 'pid=[0-9]+' <<<"$sockets" | cut -d= -f2)
  return 1
}
listener() {
  local current
  if [[ $1 == hometunnel-slowdns.service && -s /etc/hometunnel-v6/dns-dispatch-state.json ]]; then
    listener_one "$1" "$2" 15353
    return
  fi
  if [[ $1 == hometunnel-bhttp.service && ${BHTTP_ENGINE:-} == crisdev ]]; then
    if [[ -s /etc/hometunnel-v6/bhttp2-state.json ]]; then
      listener_one hometunnel-bhttp.service t 19091 || return 1
      for current in ${BHTTP_PORTS:-$3}; do listener_one hometunnel-bhttp-mux.service t "$current" || return 1; done
      return 0
    fi
    for current in ${BHTTP_PORTS:-$3}; do listener_one "$1" "$2" "$current" || return 1; done
    return 0
  fi
  listener_one "$@"
}
check() {
  local unit="$1" transport="$2" port="$3" failures=0 last=0 healthy=0
  [[ ! -f ${V6_STATE_DIR:-/etc/hometunnel-v6}/stopped-services/$unit ]] || return 0
  if [[ $unit == hometunnel-udpx.service && -s /etc/hometunnel-v6/udpx-1707-reservation.json ]] && grep -q '"phase": "preparing"' /etc/hometunnel-v6/udpx-1707-reservation.json; then return 0; fi
  case "$unit" in
    hometunnel-bhttp.service|hometunnel-bhttp2.service|hometunnel-bhttp-mux.service)
      if [[ -s /etc/hometunnel-v6/bhttp2-state.json ]] && grep -q '"phase": "preparing"' /etc/hometunnel-v6/bhttp2-state.json; then return 0; fi
      ;;
    hometunnel-slowdns.service|hometunnel-slipstream.service|hometunnel-dns-dispatch.service|hometunnel-masterdns.service)
      if [[ -s /etc/hometunnel-v6/dns-dispatch-state.json ]] && grep -q '"phase": "preparing"' /etc/hometunnel-v6/dns-dispatch-state.json; then return 0; fi
      if [[ -s /etc/hometunnel-v6/masterdns.json ]] && grep -q '"phase": "preparing"' /etc/hometunnel-v6/masterdns.json; then return 0; fi
      ;;
  esac
  # Deliberately disabled/absent services must remain disabled.
  systemctl is-enabled --quiet "$unit" || return 0
  if systemctl is-active --quiet "$unit"; then
    if [[ $transport == state ]] || listener "$unit" "$transport" "$port"; then healthy=1; fi
  fi
  if ((healthy)); then rm -f "$state/$unit.fail"; return 0; fi
  if [[ -f $state/$unit.fail ]]; then read -r failures <"$state/$unit.fail"; fi
  [[ $failures =~ ^[0-9]+$ ]] || failures=0
  failures=$((failures+1)); printf '%s\n' "$failures" >"$state/$unit.fail"
  ((failures >= 3)) || return 0
  if [[ -f $state/$unit.restart ]]; then read -r last <"$state/$unit.restart"; fi
  [[ $last =~ ^[0-9]+$ ]] || last=0
  ((now-last >= 1800)) || return 0
  printf '%s\n' "$now" >"$state/$unit.restart"
  echo "Unhealthy $unit after $failures checks; attempting recovery."
  if [[ $unit == hometunnel-bhttp.service ]]; then
    timeout 60 bash /usr/local/lib/hometunnel-v6/restart-bhttp.sh || { echo "Recovery failed: $unit"; return 0; }
  else
    timeout 30 systemctl restart "$unit" || { echo "Recovery failed: $unit"; return 0; }
  fi
  if systemctl is-active --quiet "$unit" && { [[ $transport == state ]] || listener "$unit" "$transport" "$port"; }; then
    rm -f "$state/$unit.fail"; echo "Recovery verified: $unit"
  else
    echo "Recovery not verified: $unit"
  fi
}
# Reconcile exact obsolete rules left by a late persistence/third-party restore.
# Do not restart a working VPN merely because a legacy rule reappeared.
if [[ -x /usr/local/libexec/hometunnel-retire-iptables-rules ]]; then
  /usr/local/libexec/hometunnel-retire-iptables-rules --if-ready || echo 'ENG UDP firewall reconciliation failed; inspect migration logs.' >&2
fi
# Check the protocol's own listener; UDP services are not probed with fake logins.
while read -r unit transport port; do check "$unit" "$transport" "$port"; done <<'UNITS'
hometunnel-xray.service t 13107
hometunnel-v6-dropbear.service t 143
hometunnel-v6-ssh-backend.service t 2222
hometunnel-v6-sshws.service t 3103
hometunnel-v6-payloadgate.service t 3102
hometunnel-v6-tlsmux.service t 9443
hometunnel-slowdns.service u 53
hometunnel-slipstream.service u 5300
hometunnel-dns-dispatch.service u 53
hometunnel-bhttp2.service t 19092
hometunnel-bhttp-mux.service state 0
hysteria1-server.service u 36712
hysteria2-server.service u 443
zivpn.service u 5667
hometunnel-udp-custom.service u 36717
hometunnel-socksip.service state 0
hometunnel-badvpn.service state 0
hometunnel-openvpn-udp.service u 1194
hometunnel-openvpn-tcp.service t 11940
hometunnel-openvpn-gateway.service t 1194
hometunnel-openvpn-stunnel.service t 8433
hometunnel-openvpn-bshield.service t 10081
wg-quick@wg0.service u 4000
nginx.service state 0
haproxy.service t 443
UNITS
# These ports are configurable: read the installed production settings.
for item in 'bhttp BHTTP_PORT hometunnel-bhttp.service' 'hcr HCR_PORT hometunnel-hcr.service' 'hcr-tls HCR_TLS_PORT hometunnel-hcr-tls.service'; do
  read -r config variable unit <<<"$item"
  file="/etc/hometunnel-v6/$config.env"
  [[ -f $file ]] || continue
  source "$file"
  port="${!variable:-}"
  [[ $port =~ ^[0-9]+$ ]] && check "$unit" t "$port"
done
if [[ -s /etc/hometunnel-v6/fastdns.json ]]; then
  fastdns_port="$(jq -r '.port // empty' /etc/hometunnel-v6/fastdns.json)"
  [[ $fastdns_port =~ ^[0-9]+$ ]] && check hometunnel-fastdns.service u "$fastdns_port"
fi
if [[ -s /etc/hometunnel-v6/udpx.json ]]; then
  udpx_port="$(jq -r '.port // empty' /etc/hometunnel-v6/udpx.json)"
  [[ $udpx_port =~ ^[0-9]+$ ]] && check hometunnel-udpx.service u "$udpx_port"
fi
if [[ -s /etc/hometunnel-v6/masterdns.json ]]; then check hometunnel-masterdns.service u 15354; fi
exit 0
