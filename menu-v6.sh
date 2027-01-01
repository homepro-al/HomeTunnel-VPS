#!/usr/bin/env bash
# This is an interactive UI: a rejected username, missing account, or cancelled
# action must return to the current menu rather than terminate the whole UI.
set -uo pipefail

# The stable command is a symlink in /usr/local/bin, so resolve it before
# locating the companion account-management scripts.
script_path="$(readlink -f -- "${BASH_SOURCE[0]}")"
script_dir="$(cd -- "$(dirname -- "$script_path")" && pwd)"
state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
source "$script_dir/fresh-transport-options.sh"

# GF visual language, kept terminal-safe: colour is disabled when output is
# redirected so account links and scripts remain clean plain text.
if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
  RED=$'\033[1;31m'; GREEN=$'\033[1;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[1;34m'; CYAN=$'\033[1;36m'; WHITE=$'\033[1;37m'; BOLD=$'\033[1m'; NC=$'\033[0m'
else
  RED= GREEN= YELLOW= BLUE= CYAN= WHITE= BOLD= NC=
fi

line() { printf '%b══════════════════════════════════════════════════════════════════════════════%b\n' "$CYAN" "$NC"; }
menu_title() { line; printf '                 %b%s%b\n' "$BOLD" "$1" "$NC"; line; }
item() { printf '  [%b%02d%b] %s\n' "$YELLOW" "$1" "$NC" "$2"; }
# Normalize displayed two-digit choices without Bash octal interpretation.
read_menu_option() {
  local value
  read -r -p "$2" value || return 1
  if [[ $value =~ ^[0-9]{1,9}$ ]]; then value=$((10#$value)); fi
  printf -v "$1" '%s' "$value"
}
back_item() { printf '  [%b00%b] Back\n' "$YELLOW" "$NC"; }

# Live listener snapshot, refreshed once per dashboard render.
# Status values: 2 = listening on a public/wildcard address, 1 = loopback only, 0 = closed.
LIVE_TCP=()
LIVE_UDP=()
LIVE_NAT=''
refresh_live_ports() {
  LIVE_TCP=(); LIVE_UDP=(); LIVE_NAT=''
  local netid state recvq sendq local_addr peer addr port val
  while read -r netid state recvq sendq local_addr peer; do
    [[ $netid == tcp* || $netid == udp* ]] || continue
    addr="${local_addr%:*}"; port="${local_addr##*:}"
    [[ $port =~ ^[0-9]+$ ]] || continue
    if [[ $addr == 127.* || $addr == '[::1]' || $addr == ::1 ]]; then val=1; else val=2; fi
    if [[ $netid == tcp* ]]; then
      (( ${LIVE_TCP[$port]:-0} < val )) && LIVE_TCP[$port]=$val
    else
      (( ${LIVE_UDP[$port]:-0} < val )) && LIVE_UDP[$port]=$val
    fi
  done <<< "$(ss -tuln 2>/dev/null)"
  LIVE_NAT="$(iptables -t nat -L -n 2>/dev/null || true)"
}
live_port_mark() {
  local proto="$1" spec="$2" tokens='' token lo hi k st best=0
  local rest="$spec"
  while [[ $rest =~ ([0-9]+(-[0-9]+)?)(.*) ]]; do
    tokens+="${BASH_REMATCH[1]}"$'\n'
    rest="${BASH_REMATCH[3]}"
  done
  [[ -n $tokens ]] || { printf '%s·%s' "$WHITE" "$NC"; return; }
  while read -r token; do
    [[ -n $token ]] || continue
    if [[ $token == *-* ]]; then
      lo="${token%-*}"; hi="${token#*}"
      if [[ $proto == tcp || $proto == both ]]; then
        for k in "${!LIVE_TCP[@]}"; do
          if (( 10#$k >= 10#$lo && 10#$k <= 10#$hi )); then
            (( ${LIVE_TCP[$k]:-0} > best )) && best=${LIVE_TCP[$k]}
          fi
        done
      fi
      if [[ $proto == udp || $proto == both ]]; then
        for k in "${!LIVE_UDP[@]}"; do
          if (( 10#$k >= 10#$lo && 10#$k <= 10#$hi )); then
            (( ${LIVE_UDP[$k]:-0} > best )) && best=${LIVE_UDP[$k]}
          fi
        done
      fi
      if (( best < 2 )) && [[ -n $LIVE_NAT ]] && [[ $LIVE_NAT =~ (^|[^0-9])($lo|$hi)([^0-9]|$) ]]; then
        (( best < 1 )) && best=1
      fi
    else
      token=$((10#$token))
      st=0
      if [[ $proto == tcp || $proto == both ]]; then
        (( ${LIVE_TCP[$token]:-0} > st )) && st=${LIVE_TCP[$token]:-0}
      fi
      if [[ $proto == udp || $proto == both ]]; then
        (( ${LIVE_UDP[$token]:-0} > st )) && st=${LIVE_UDP[$token]:-0}
      fi
      (( st > best )) && best=$st
    fi
  done <<< "$tokens"
  if (( best == 2 )); then printf '%s✓%s' "$GREEN" "$NC"
  elif (( best == 1 )); then printf '%s~%s' "$YELLOW" "$NC"
  else printf '%s✗%s' "$RED" "$NC"
  fi
}
port_row() {
  local m1='' m2=''
  [[ -n ${5:-} ]] && m1="$(live_port_mark "$5" "$2") "
  [[ -n ${6:-} ]] && m2="$(live_port_mark "$6" "$4") "
  printf '  %b• %-12s%b %b%-24s%b %b• %-12s%b %b%s%b\n' \
    "$WHITE" "$1" "$NC" "$GREEN" "${m1}${2}" "$NC" "$WHITE" "$3" "$NC" "$GREEN" "${m2}${4}" "$NC"
}
pause() { echo; read -r -p 'Press Enter to continue... ' _; }
ask_account() { read -r -p 'Username: ' account; read -r -p 'Validity (days): ' validity; }
primary_domain() { jq -r '.primaryDomain' "$state_dir/routes.json"; }
load_service_options() { [[ -r "$state_dir/service-options.env" ]] && source "$state_dir/service-options.env"; }
load_runtime() { [[ -r "$state_dir/runtime.env" ]] && source "$state_dir/runtime.env"; export V6_CERT_FILE="${V6_CERT_FILE:-${V6_STORED_CERT_FILE:-}}" V6_KEY_FILE="${V6_KEY_FILE:-${V6_STORED_KEY_FILE:-}}"; }
pick_account_rows() {
  local rows="$1" label="$2" choice count i
  account= identity= selected_local=
  count="$(jq -er 'length' <<<"$rows")" || { echo 'Could not read the account list.'; return 1; }
  ((count > 0)) || { echo "No $label accounts available."; pause; return 1; }
  menu_title "SELECT $label ACCOUNT"
  for ((i=0; i<count; i++)); do item "$((i+1))" "$(jq -r --argjson i "$i" '.[$i].label' <<<"$rows")"; done
  back_item
  read_menu_option choice '  ► Select an account: ' || return 1
  [[ $choice != 0 ]] || return 1
  if [[ ! $choice =~ ^[0-9]{1,9}$ ]] || ((choice < 1 || choice > count)); then
    echo 'Invalid selection. Returning to the accounts menu.'; return 1
  fi
  account="$(jq -r --argjson i "$((choice-1))" '.[$i].account' <<<"$rows")"
  identity="$(jq -r --argjson i "$((choice-1))" '.[$i].identity // empty' <<<"$rows")"
  selected_local="$(jq -r --argjson i "$((choice-1))" '.[$i].local // false' <<<"$rows")"
}
pick_account_store() {
  local rows
  rows="$(jq -c --arg field "${2:-name}" '[.[] | {account:.[$field],label:.[$field]}]' "$1")" || { echo 'Could not read the account list.'; return 1; }
  pick_account_rows "$rows" "${3:-Account}"
}
pick_ssh_account() {
  local rows
  rows="$(python3 "$script_dir/ssh-account-types.py" "$state_dir/ssh-users.json" | jq -c --arg kind "$1" '[.[] | select(.accountType == $kind) | {account:.name,label:(.name + " | vence " + .expiresAt)}]')" || { echo 'Could not read the SSH account list.'; return 1; }
  pick_account_rows "$rows" "$1"
}
pick_certificate() {
  local rows count
  if ! rows="$(bash "$script_dir/app-ssh-auth.sh" choices "$1")"; then
    echo 'Could not load certificate accounts. Check the previous error.'; pause; return 1
  fi
  count="$(jq -er 'if type == "array" then length else error("invalid account list") end' <<<"$rows")" || { echo 'Certificate account list is invalid.'; pause; return 1; }
  if ((count == 0)); then
    case "$1" in
      renew) echo 'No locally issued certificate bundles to renew.'
        echo 'Shared authorizations must be renewed on the VPS that issued the original certificate.'
        echo 'If this VPS issued it, its private bundle may be missing or the account may have been deleted.' ;;
      gen) echo 'No active locally issued certificate bundles to export. Export from the issuing VPS.' ;;
      shared-revoke) echo 'No active shared authorizations to delete.' ;;
      *) echo 'No matching certificate identities.' ;;
    esac
    pause; return 1
  fi
  pick_account_rows "$rows" Certificate
}


show_dns_transport_ports() {
  local slipstream_display='Not installed' masterdns_display='Not installed' icmp_display='Not installed'
  if [[ -s "$state_dir/dns-dispatch-state.json" ]] &&
     jq -e '.phase == "active" and (.slipDomain | type == "string" and length > 0)' "$state_dir/dns-dispatch-state.json" >/dev/null 2>&1; then
    slipstream_display='53 UDP (shared)'
  fi
  if [[ -s "$state_dir/masterdns.json" ]] &&
     jq -e '.owner == "eng-masterdns" and .phase == "active"' "$state_dir/masterdns.json" >/dev/null 2>&1; then
    masterdns_display='53 UDP (shared)'
  fi
  if [[ -s "$state_dir/icmp.json" ]] &&
     jq -e '.owner == "eng-eic1"' "$state_dir/icmp.json" >/dev/null 2>&1; then
    icmp_display='ICMP Echo (no port)'
  fi
  port_row 'VayDNS:' '53 UDP backend' 'Slipstream:' "$slipstream_display" 'udp' 'udp'
  port_row 'MasterDNS:' "$masterdns_display" 'ICMP + SSH:' "$icmp_display" 'udp' 'tcp'
}

show_ports() {
  local server_ip os_name arch cores now ram cpu buffer idle idle2 total total2 work
  server_ip="$(PATH="$PATH:/usr/sbin:/sbin" detected_vps_ipv4 2>/dev/null)" || server_ip=''
  if [[ -z $server_ip ]]; then
    server_ip="$(hostname -I 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^127\./) {print $i; exit}}')"
  fi
  server_ip="${server_ip:-Not detected}"
  os_name="$(. /etc/os-release 2>/dev/null; printf '%s %s' "${ID:-Linux}" "${VERSION_ID:-}")"
  os_name="${os_name^^}"; arch="$(uname -m)"; cores="$(nproc 2>/dev/null || echo '?')"; now="$(date -u '+%H:%M GMT')"
  ram="$(free 2>/dev/null | awk '/^Mem:/ {printf "%.1f%%", ($3/$2)*100}' || echo n/a)"
  buffer="$(free -m 2>/dev/null | awk '/^Mem:/ {print ($6+$7) "M"}' || echo n/a)"
  # A short second sample avoids top-format and locale dependencies.
  read -r total idle < <(awk '/^cpu / {t=0; for(i=2;i<=NF;i++) t+=$i; print t,$5; exit}' /proc/stat)
  sleep 0.16
  read -r total2 idle2 < <(awk '/^cpu / {t=0; for(i=2;i<=NF;i++) t+=$i; print t,$5; exit}' /proc/stat)
  work=$((total2-total)); ((work>0)) && cpu="$(awk -v i="$idle2" -v p="$idle" -v t="$work" 'BEGIN {printf "%.1f%%", 100-(i-p)*100/t}')" || cpu='n/a'
  line
  printf '              %b>>>>  HOME TUNNEL  ★  SCRIPT  <<<<%b\n' "$YELLOW" "$NC"
  line
  printf '  %b%-7s%b %-18s  %b%-6s%b %-12s  %b%-7s%b %s\n' "$WHITE" "OS:" "$NC" "$os_name" "$WHITE" "Arch:" "$NC" "$arch" "$WHITE" "Cores:" "$NC" "$cores"
  printf '  %b%-7s%b %-18s  %b%-6s%b %-12s  %b%-7s%b %bONLINE%b\n' "$WHITE" "IP:" "$NC" "$server_ip" "$WHITE" "Time:" "$NC" "$now" "$WHITE" "Status:" "$NC" "$GREEN" "$NC"
  printf '%b------------------------------ PORTS & PROTOCOLS ------------------------------%b\n' "$RED" "$NC"
  refresh_live_ports
  printf '  %b✓%s open   %b~%s local/redirect   %b✗%s closed   (live sockets)\n' "$GREEN" "$NC" "$YELLOW" "$NC" "$RED" "$NC"
  port_row 'SSH:' '22 , 143' 'DNSTT:' '53 UDP' 'tcp' 'udp'
  port_row 'SSL:' '443' 'SSH WS TLS:' '443' 'tcp' 'tcp'
  port_row 'SSH Payload:' '80, 8080, 8880' 'Hysteria 2:' '443 UDP' 'tcp' 'udp'
  port_row 'SSH WS:' '80,8080,8880,2082,2086' 'BadVPN:' '7300 TCP' 'tcp' 'tcp'
  port_row 'Hysteria 1:' '20000-50000' 'ZiVPN:' '6000-19999' 'udp' 'udp'
  local socksip_display='1195-3999 UDP'
  if [[ -s "$state_dir/udpx-1707-reservation.json" ]] && jq -e '.schema == 1 and .owner == "eng-udpx-1707" and .port == 1707' "$state_dir/udpx-1707-reservation.json" >/dev/null 2>&1; then
    socksip_display='1195-1706,1708-3999 UDP'
  fi
  port_row 'UDPCustom:' '50001-65535 UDP' 'SocksIP:' "$socksip_display" 'udp' 'udp'
  port_row 'OpenVPN:' '1194 TCP/UDP' 'OVPN SSL:' '8433' 'both' 'tcp'
  local fastdns_port='' udpx_port='' fastdns_display='Not installed' udpx_display='Not installed'
  if [[ -s "$state_dir/fastdns.json" ]]; then
    fastdns_port="$(jq -r '.port // empty' "$state_dir/fastdns.json")"
    [[ $fastdns_port =~ ^[0-9]+$ ]] && fastdns_display="$fastdns_port UDP"
  fi
  if [[ -s "$state_dir/udpx.json" ]]; then
    udpx_port="$(jq -r '.port // empty' "$state_dir/udpx.json")"
    [[ $udpx_port =~ ^[0-9]+$ ]] && udpx_display="$udpx_port UDP"
  fi
  if [[ -n $fastdns_port || -n $udpx_port ]]; then
    port_row 'FAST DNS:' "$fastdns_display" 'UDPx:' "$udpx_display" 'udp' 'udp'
  fi
  port_row 'OVPN WS:' '80,8080,8880,443 TLS' 'WireGuard:' '4000 UDP' 'tcp' 'udp'
  if [[ -s "$state_dir/xray-settings.json" ]]; then
    local shadowsocks_port
    port_row 'Xray TLS:' '443 TCP' 'REALITY:' '443 TCP' 'tcp' 'tcp'
    shadowsocks_port="$(jq -r '.shadowsocks.port // empty' "$state_dir/xray-settings.json")"
    if [[ $shadowsocks_port =~ ^[0-9]+$ ]]; then port_row 'gRPC TLS:' '443 TCP' 'SS2022:' "$shadowsocks_port TCP" 'tcp' 'tcp'; fi
  fi
  local bhttp_label='BHTTP:'
  [[ ! -s "$state_dir/bhttp2-state.json" ]] || bhttp_label='BHTTP v1/v2:'
  local hcr_display hcr_ntls='Not installed' hcr_tls='Not installed'
  if [[ -r "$state_dir/hcr.env" ]]; then
    hcr_ntls="$(source "$state_dir/hcr.env"; printf '%s NTLS' "${HCR_PORT:-8881}")"
  fi
  if [[ -r "$state_dir/hcr-tls.env" ]]; then
    hcr_tls="$(source "$state_dir/hcr-tls.env"; printf '%s TLS' "${HCR_TLS_PORT:-8444}")"
  fi
  if [[ $hcr_ntls == 'Not installed' ]]; then
    hcr_display="$hcr_tls"
  elif [[ $hcr_tls == 'Not installed' ]]; then
    hcr_display="$hcr_ntls"
  else
    hcr_display="$hcr_ntls / $hcr_tls"
  fi
  port_row "$bhttp_label" "$(if [[ -r "$state_dir/bhttp.env" ]]; then source "$state_dir/bhttp.env"; ports="${BHTTP_PORTS:-${BHTTP_PORT:-}}"; printf '%s TCP' "${ports// /, }"; else printf 'not installed'; fi)" 'HCR:' "$hcr_display" 'tcp' 'tcp'
  show_dns_transport_ports
  printf '%b----------------------------- SYSTEM RESOURCES -----------------------------%b\n' "$RED" "$NC"
  printf '  %bRAM used:%b  %-15s  %bCPU used:%b  %-13s  %bCache:%b  %s\n' "$WHITE" "$NC" "$ram" "$WHITE" "$NC" "$cpu" "$WHITE" "$NC" "$buffer"
  line
}

wireguard_menu() {
  while true; do
    clear; menu_title 'MANAGE WIREGUARD ACCOUNTS'
    item 1 'Create WireGuard account'; item 2 'Renew WireGuard account'; item 3 'Delete WireGuard account'; item 4 'List WireGuard accounts'; item 5 'Show WireGuard link'; item 6 'Show WireGuard client configuration'; item 7 'Delete accounts vencidas'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) ask_account; bash "$script_dir/wireguard-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then read -r -p 'Validity (days): ' validity; bash "$script_dir/wireguard-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then bash "$script_dir/wireguard-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/wireguard-accounts.sh" list; pause ;;
      5) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then bash "$script_dir/wireguard-accounts.sh" link "$account"; pause; fi ;;
      6) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then bash "$script_dir/wireguard-accounts.sh" config "$account"; pause; fi ;;
      7) bash "$script_dir/wireguard-accounts.sh" cleanup; pause ;;
      0) return ;; *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}

pick_openvpn_certificate() {
  local rows
  rows="$(jq -c '[.certificates[] | {account:.id,label:(.label + " | " + .id + " | " + .status + " | " + .notAfter)}]' "$state_dir/openvpn-certificates.json")" || { echo 'Enable certificate support first.'; return 1; }
  pick_account_rows "$rows" 'OpenVPN certificate'
}

openvpn_certificate_menu() {
  while true; do
    clear; menu_title 'OPENVPN CERTIFICATE ACCOUNTS'
    item 1 'Create unique device certificate'
    item 2 'Renew certificate'
    item 3 'Revoke certificate and its active sessions'
    item 4 'List certificate accounts'
    item 5 'Export private certificate bundle for Gen'
    item 6 'Delete certificate account'
    back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) read -r -p 'Device/account name: ' account; read -r -p 'Validity (days): ' validity; bash "$script_dir/openvpn-certificates.sh" create "$account" "$validity"; pause ;;
      2) if pick_openvpn_certificate; then read -r -p 'New validity (days): ' validity; bash "$script_dir/openvpn-certificates.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_openvpn_certificate; then bash "$script_dir/openvpn-certificates.sh" revoke "$account"; pause; fi ;;
      4) bash "$script_dir/openvpn-certificates.sh" list; pause ;;
      5) if pick_openvpn_certificate; then echo 'PRIVATE: the bundle contains the unique private key of the client. Copy only to your secured Gen.'; bash "$script_dir/openvpn-certificates.sh" export "$account"; pause; fi ;;
      6) if pick_openvpn_certificate; then read -r -p 'Revoke, disconnect and delete this certificate account? [y/N] ' confirm; [[ "$confirm" =~ ^[Yy]$ ]] && bash "$script_dir/openvpn-certificates.sh" delete "$account"; pause; fi ;;
      0) return ;; *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}

openvpn_menu() {
  while true; do
    clear; menu_title 'MANAGE OPENVPN ACCOUNTS'
    item 1 'Create OpenVPN account'; item 2 'Renew OpenVPN account'; item 3 'Reset OpenVPN password'; item 4 'Delete OpenVPN account'; item 5 'List OpenVPN accounts'; item 6 'Show generator details'; item 7 'Show generic .ovpn profile'; item 8 'Delete expired OpenVPN accounts'; item 9 'Create/update FastDNS profile with certificate'; item 10 'Show UDPx details for Gen'; item 11 'Manage OpenVPN certificate accounts'; item 12 'Create special UDPX .ovpn profile'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) ask_account; V6_DOMAIN="$(primary_domain)" bash "$script_dir/openvpn-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then read -r -p 'Validity in days: ' validity; bash "$script_dir/openvpn-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then bash "$script_dir/openvpn-accounts.sh" reset-password "$account"; pause; fi ;;
      4) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then bash "$script_dir/openvpn-accounts.sh" delete "$account"; pause; fi ;;
      5) bash "$script_dir/openvpn-accounts.sh" list; pause ;;
      6) bash "$script_dir/openvpn-accounts.sh" generator; pause ;;
      7) cat /etc/openvpn/client-template.ovpn 2>/dev/null || echo 'OpenVPN is not installed.'; pause ;;
      8) bash "$script_dir/openvpn-accounts.sh" cleanup; pause ;;
      9) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then read -r -p 'FastDNS profile validity in days: ' validity; bash "$script_dir/openvpn-accounts.sh" fastdns-profile "$account" "$validity"; pause; fi ;;
      10) bash "$script_dir/udpx-manage.sh" details; pause ;;
      11) openvpn_certificate_menu ;;
      12) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then read -r -p "Device HWID [${account}-device-1]: " hwid; hwid="${hwid:-${account}-device-1}"; bash "$script_dir/udpx-manage.sh" profile "$account" "$hwid"; pause; fi ;;
      0) return ;; *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}

hysteria1_menu() {
  while true; do
    clear; menu_title 'MANAGE HYSTERIA 1 ACCOUNTS'
    item 1 'Create Hysteria 1 account'
    item 2 'Renew Hysteria 1 account'
    item 3 'Delete Hysteria 1 account'
    item 4 'List Hysteria 1 accounts'
    item 5 'Edit Hysteria 1 speeds'
    back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) ask_account; load_service_options; read -r -p 'Password (Enter to generate one): ' password; V6_DOMAIN="$(primary_domain)" bash "$script_dir/hysteria1-accounts.sh" create "$account" "$validity" "${password:-$(openssl rand -hex 12)}"; unset password; pause ;;
      2) if pick_account_store "$state_dir/hysteria1-users.json" name 'Hysteria 1'; then read -r -p 'Validity (days): ' validity; bash "$script_dir/hysteria1-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/hysteria1-users.json" name 'Hysteria 1'; then bash "$script_dir/hysteria1-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/hysteria1-accounts.sh" list; pause ;;
      5) read -r -p 'Upload Mbps: ' up; read -r -p 'Download Mbps: ' down; bash "$script_dir/hysteria1-accounts.sh" speed "$up" "$down"; pause ;;
      0) return ;;
      *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}

hysteria2_menu() {
  while true; do
    clear; menu_title 'MANAGE HYSTERIA 2 ACCOUNTS'
    item 1 'Create Hysteria 2 account'; item 2 'Renew Hysteria 2 account'; item 3 'Delete Hysteria 2 account'; item 4 'List Hysteria 2 accounts'; item 5 'Show Hysteria 2 link'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) ask_account; load_service_options; V6_DOMAIN="$(primary_domain)" bash "$script_dir/hysteria2-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/hysteria2-users.json" name 'Hysteria 2'; then read -r -p 'Validity (days): ' validity; bash "$script_dir/hysteria2-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/hysteria2-users.json" name 'Hysteria 2'; then bash "$script_dir/hysteria2-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/hysteria2-accounts.sh" list; pause ;;
      5) if pick_account_store "$state_dir/hysteria2-users.json" name 'Hysteria 2'; then bash "$script_dir/hysteria2-accounts.sh" uri "$account"; pause; fi ;;
      0) return ;; *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}

settings_menu() {
  clear
  menu_title 'DOMAIN & OBFUSCATION SETTINGS'
  echo
  bash "$script_dir/service-options-v6.sh"
  pause
}

zivpn_menu() {
  while true; do
    clear
    menu_title 'MANAGE ZIVPN ACCOUNTS'
    item 1 'Create account'
    item 2 'Renew account'
    item 3 'Delete account'
    item 4 'List accounts'
    back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) read -r -p 'Password / username: ' account; read -r -p 'Validity (days): ' validity; V6_DOMAIN="$(primary_domain)" bash "$script_dir/zivpn-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/zivpn-users.json" password ZiVPN; then read -r -p 'Validity (days): ' validity; V6_DOMAIN="$(primary_domain)" bash "$script_dir/zivpn-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/zivpn-users.json" password ZiVPN; then bash "$script_dir/zivpn-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/zivpn-accounts.sh" list; pause ;;
      0) return ;;
      *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}
utilities_menu() {
  while true; do
    clear; menu_title 'SYSTEM UTILITIES'
    item 1 'BBR status'; item 2 'Enable native kernel BBR'; item 3 'Check Netflix / streaming region'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in 1) bash "$script_dir/utilities-v6.sh" status; pause;; 2) bash "$script_dir/utilities-v6.sh" enable-bbr; pause;; 3) bash "$script_dir/utilities-v6.sh" netflix; pause;; 0) return;; *) printf '%bInvalid option.%b\n' "$RED" "$NC"; sleep 1;; esac
  done
}
maintenance_menu() {
  while true; do
    clear; menu_title 'SERVICE CONTROL'
    item 1 'Restart SSH services'; item 2 'Restart UDP services'; item 3 'Restart OpenVPN services'; item 4 'Restart WireGuard'; item 5 'Restart all HomeTunnel services'; item 6 'Create backup of managed state'; item 7 'Delete expired managed accounts'; item 8 'View protocol logs'; item 9 'Start service'; item 10 'Stop service'; item 11 'Service status'; item 12 'Install / manage UDPx'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) bash "$script_dir/maintenance-v6.sh" restart ssh; pause;; 2) bash "$script_dir/maintenance-v6.sh" restart udp; pause;; 3) bash "$script_dir/maintenance-v6.sh" restart openvpn; pause;; 4) bash "$script_dir/maintenance-v6.sh" restart wireguard; pause;; 5) read -r -p 'Restart all managed services? [y/N] ' confirm; [[ "$confirm" =~ ^[Yy]$ ]] && bash "$script_dir/maintenance-v6.sh" restart all; pause;; 6) bash "$script_dir/maintenance-v6.sh" backup; pause;; 7) read -r -p 'Delete expired managed accounts? [y/N] ' confirm; [[ "$confirm" =~ ^[Yy]$ ]] && bash "$script_dir/maintenance-v6.sh" cleanup; pause;; 8) protocol_logs_menu;; 9) service_state_menu start;; 10) service_state_menu stop;; 11) service_state_menu status;; 12) bash "$script_dir/udpx-menu.sh"; pause;; 0) return;; *) printf '%bInvalid option.%b\n' "$RED" "$NC"; sleep 1;;
    esac
  done
}

service_state_menu() {
  local action="$1" selected group rows number label status
  while true; do
    clear; menu_title "${action^^} SERVICES"
    if rows="$(python3 "$script_dir/service-control.py" menu-status)"; then
      while IFS=$'\t' read -r number label status; do
        [[ $number =~ ^[1-9]$ ]] && item "$number" "$label [$status]"
      done <<< "$rows"
    else
      item 1 'Hysteria 1 [Unknown]'; item 2 'Slipstream [Unknown]'; item 3 'ZiVPN [Unknown]'; item 4 'UDP Custom [Unknown]'
      item 5 'Solo BHTTP v1 [Unknown]'; item 6 'Solo BHTTP v2 [Unknown]'; item 7 'BHTTP v1/v2 y frontend compartido [Unknown]'
      item 8 'FAST DNS [Unknown]'; item 9 'UDPx [Unknown]'; item 10 'MasterDNS [Unknown]'; item 11 'ICMP + SSH experimental [Unknown]'
    fi
    back_item
    read_menu_option selected '  ► Select a service: ' || return
    case "$selected" in
      1) group=hysteria1;; 2) group=slipstream;; 3) group=zivpn;; 4) group=udpcustom;;
      5) group=bhttp1;; 6) group=bhttp2;; 7) group=bhttp;; 8) group=fastdns;; 9) group=udpx;; 10) group=masterdns;; 11) group=icmp;; 0) return;; *) echo 'Invalid option.'; continue;;
    esac
    if [[ $action == stop ]]; then echo 'Stopping this will disconnect the protocol. Accounts and configuration are preserved.'; fi
    python3 "$script_dir/service-control.py" "$action" "$group"
    pause
  done
}

protocol_logs_menu() {
  while true; do
    clear; menu_title 'PROTOCOL LOGS (LAST 100 LINES)'
    item 1 'SSH bridge'; item 2 'OpenVPN transports'; item 3 'Hysteria 1'; item 4 'Hysteria 2'; item 5 'WireGuard'; item 6 'ZiVPN'; item 7 'SlowDNS'; item 8 'UDP Custom / BadVPN'; item 9 'SocksIP UDP'; item 10 'HCR NTLS / TLS'; item 11 'BHTTP'; item 12 'Xray'; item 13 'FAST DNS'; item 14 'UDPx'; item 15 'MasterDNS'; item 16 'ICMP + SSH'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) bash "$script_dir/maintenance-v6.sh" logs ssh; pause;; 2) bash "$script_dir/maintenance-v6.sh" logs openvpn; pause;; 3) bash "$script_dir/maintenance-v6.sh" logs hysteria1; pause;; 4) bash "$script_dir/maintenance-v6.sh" logs hysteria2; pause;; 5) bash "$script_dir/maintenance-v6.sh" logs wireguard; pause;; 6) bash "$script_dir/maintenance-v6.sh" logs zivpn; pause;; 7) bash "$script_dir/maintenance-v6.sh" logs slowdns; pause;; 8) bash "$script_dir/maintenance-v6.sh" logs udpcustom; pause;; 9) bash "$script_dir/maintenance-v6.sh" logs socksip; pause;; 10) bash "$script_dir/maintenance-v6.sh" logs hcr; pause;; 11) bash "$script_dir/maintenance-v6.sh" logs bhttp; pause;; 12) bash "$script_dir/maintenance-v6.sh" logs xray; pause;; 13) bash "$script_dir/maintenance-v6.sh" logs fastdns; pause;; 14) bash "$script_dir/maintenance-v6.sh" logs udpx; pause;; 15) bash "$script_dir/maintenance-v6.sh" logs masterdns; pause;; 16) bash "$script_dir/maintenance-v6.sh" logs icmp; pause;; 0) return;; *) printf '%bInvalid option.%b\n' "$RED" "$NC"; sleep 1;;
    esac
  done
}

ssh_menu() {
  while true; do
    clear; menu_title 'MANAGE SSH ACCOUNTS'; item 1 'Create SSH account (with device / data / speed limits)'; item 2 'Renew SSH account'; item 3 'Delete SSH account'; item 4 'List SSH accounts'; item 5 'App certificate accounts'; item 6 'Edit user limits (device / data / speed)'; item 7 'SSH users full status (limits / online / banner)'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in 1) ask_account; bash "$script_dir/ssh-accounts.sh" create "$account" "$validity"; pause;; 2) if pick_ssh_account password; then read -r -p 'Validity (days): ' validity; bash "$script_dir/ssh-accounts.sh" renew "$account" "$validity"; pause; fi;; 3) if pick_ssh_account password; then bash "$script_dir/ssh-accounts.sh" delete "$account"; pause; fi;; 4) bash "$script_dir/ssh-accounts.sh" list; pause;; 5) app_cert_menu;; 6) if pick_ssh_account password; then bash "$script_dir/ssh-accounts.sh" limits "$account"; pause; fi;; 7) bash "$script_dir/user-limits.sh" status; pause;; 0) return;; *) echo 'Invalid option.'; sleep 1;; esac
  done
}

app_cert_menu() {
  while true; do
    clear; menu_title 'APP CERTIFICATE ACCOUNTS'
    item 1 'Create certificate account'; item 2 'Renew certificate account'; item 3 'Revoke certificate account'; item 4 'List certificate accounts'; item 5 'Export certificate for Gen'; item 6 'Show certificate connection details'; item 7 'Export shared authorization for another VPS'; item 8 'Paste shared authorization JSON'; item 9 'Revoke a shared certificate identity'; item 10 'Delete certificate account and all its identities'; item 11 'Show this VPS proxy details (public JSON)'; item 12 'Save proxy details (paste public JSON)'; back_item
    read_menu_option x '  ► Option: ' || return
    case "$x" in
      1) ask_account; bash "$script_dir/certificate-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_certificate renew; then read -r -p 'Validity (days): ' validity; bash "$script_dir/certificate-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_certificate revoke; then bash "$script_dir/app-ssh-auth.sh" revoke "$account" certificate-account --identity "$identity"; pause; fi ;;
      4) bash "$script_dir/app-ssh-auth.sh" bundle-list; pause ;;
      5) if pick_certificate gen; then bash "$script_dir/app-ssh-auth.sh" bundle-export "$account"; pause; fi ;;
      6) if pick_certificate details; then if [[ $selected_local == true ]]; then bash "$script_dir/certificate-details.sh" "$account"; else bash "$script_dir/certificate-details.sh" "$account" "$identity"; fi; pause; fi ;;
      7) if pick_certificate share; then bash "$script_dir/app-ssh-auth.sh" shared-export "$account" --identity "$identity"; pause; fi ;;
      8) bash "$script_dir/app-ssh-auth.sh" shared-import --paste; pause ;;
      9) if pick_certificate shared-revoke; then bash "$script_dir/app-ssh-auth.sh" revoke "$account" certificate-account --identity "$identity"; pause; fi ;;
      10) if pick_ssh_account certificate; then read -r -p 'Delete this certificate account and ALL its identities on this VPS? [y/N] ' confirm; [[ $confirm =~ ^[Yy]$ ]] && bash "$script_dir/ssh-accounts.sh" delete-certificate "$account"; pause; fi ;;
      11) bash "$script_dir/app-ssh-auth.sh" proxy-export; pause ;;
      12) bash "$script_dir/app-ssh-auth.sh" proxy-save; pause ;;
      0) return ;; *) echo 'Invalid option.'; sleep 1 ;;
    esac
  done
}

masterdns_menu() {
  local action zone confirm
  while true; do
    clear; menu_title 'MASTERDNS (EXISTING SSH ACCOUNTS)'
    item 1 'Configure dedicated MasterDNS domain'; item 2 'Export private details for Gen'
    item 3 'Audit MasterDNS and existing DNS tunnels'; back_item
    read_menu_option action '  ► Option: ' || return
    case "$action" in
      1) read -r -p 'Dedicated MasterDNS domain: ' zone
         echo 'Adds a route to the dispatcher; the frontend restarts briefly. Accounts and tunnel identities are preserved.'
         read -r -p 'Apply now? [y/N] ' confirm
         [[ $confirm =~ ^[Yy]$ ]] && bash "$script_dir/masterdns-manage.sh" install --domain "$zone"; pause ;;
      2) bash "$script_dir/masterdns-manage.sh" export; pause ;;
      3) bash "$script_dir/masterdns-manage.sh" audit; pause ;;
      0) return ;; *) echo 'Invalid option.' ;;
    esac
  done
}

setup_slipstream_later() {
  local primary slow confirm
  primary="$(primary_domain)" || { echo 'Could not read the installed primary domain.'; return 1; }
  load_service_options || true
  slow="${V6_SLOWDNS_NS:-}"
  if [[ -z $primary || $primary == null || -z $slow ]]; then
    echo 'First configure the existing primary domain and SlowDNS nameserver.'; return 1
  fi
  echo 'Use a separate Slipstream NS delegation to the DNS hostname of this VPS.'
  echo 'Setup briefly restarts the shared DNS frontend. Accounts and tunnel identities are preserved.'
  read -r -p 'Configure Slipstream now? [y/N] ' confirm || return
  [[ $confirm =~ ^[Yy]$ ]] || return 0
  bash "$script_dir/offer-slipstream.sh" "$primary" "$slow" ''
}

setup_icmp_later() {
  local address confirm
  address="$(icmp_setup_address "$state_dir")" || { echo 'Could not determine IPv4 for ICMP; no setup performed.'; return 1; }
  echo "ICMP will automatically use this VPS IPv4: $address"
  echo 'ICMP uses existing SSH accounts. No domain or public TCP/UDP port required.'
  read -r -p 'Configure ICMP + SSH now? [y/N] ' confirm || return
  [[ $confirm =~ ^[Yy]$ ]] || return 0
  bash "$script_dir/icmp-manage.sh" install --listen "$address"
}

optional_protocols_menu() {
  local action rows number label status slip_status master_status icmp_status
  while true; do
    slip_status=Unknown; master_status=Unknown; icmp_status=Unknown
    [[ -e "$state_dir/masterdns.json" ]] || master_status="Not installed"
    [[ -e "$state_dir/icmp.json" ]] || icmp_status="Not installed"
    if rows="$(python3 "$script_dir/service-control.py" menu-status)"; then
      while IFS=$'\t' read -r number label status; do
        case "$label" in
          Slipstream) slip_status="$status" ;;
          MasterDNS) master_status="$status" ;;
          'ICMP + SSH experimental') icmp_status="$status" ;;
        esac
      done <<< "$rows"
    fi
    clear; menu_title 'OPTIONAL PROTOCOL SETTINGS'
    item 1 "Configure Slipstream [$slip_status]"
    item 2 "Configure MasterDNS / details for Gen [$master_status]"
    item 3 "Configure ICMP + SSH [$icmp_status]"
    item 4 'Show public certificate / Slipstream details for Gen'
    item 5 'Show ICMP details for Gen'
    echo '  Already installed? Use Service control to start or stop it.'
    back_item
    read_menu_option action '  ► Option: ' || return
    case "$action" in
      1) setup_slipstream_later; pause ;;
      2) if [[ -s "$state_dir/dns-dispatch-state.json" ]]; then masterdns_menu
         else echo 'First configure Slipstream with option 01; MasterDNS needs its shared dispatcher.'; pause; fi ;;
      3) setup_icmp_later; pause ;;
      4) bash "$script_dir/dns-dispatch.sh" export; pause ;;
      5) bash "$script_dir/icmp-manage.sh" export; pause ;;
      0) return ;; *) echo 'Invalid option.' ;;
    esac
  done
}

home_tunnel_app_summary() {
  local ip
  load_service_options
  ip="$(curl -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')"
  menu_title 'HOME TUNNEL APP DETAILS'
  printf '  %bServer IP:%b    %s\n' "$BOLD" "$NC" "$ip"
  printf '  %bSSH:%b                %s:22  (accounts: menu 01)\n' "$BOLD" "$NC" "$ip"
  printf '  %bDNSTT / SlowDNS:%b    UDP 53 -> SSH 22\n' "$BOLD" "$NC"
  printf '  %bZiVPN / ZIUDP:%b      %s:5667  (accounts: menu 06)\n' "$BOLD" "$NC" "$ip"
  printf '  %bZiVPN password:%b   %s\n' "$BOLD" "$NC" "${V6_ZIVPN_PASSWORD:-}"
  printf '  %bZiVPN obfuscation:%b   %s\n' "$BOLD" "$NC" "${V6_ZIVPN_OBFS:-}"
  printf '  %bHysteria 2:%b         UDP 443  (menu 03)\n' "$BOLD" "$NC"
  printf '  %bOpenVPN:%b            UDP 1194 (%s)\n' "$BOLD" "$NC" "$state_dir"
  printf '  %bXray:%b               TCP 443 VLESS Reality (menu 07)\n' "$BOLD" "$NC"
  echo
  echo 'Copy these values only from your secure terminal; they are credentials.'
}

while true; do
  load_runtime
  clear
  show_ports
  echo
  item 1 'Manage SSH accounts (SSH / SlowDNS / UDP Custom / SocksIP)'
  item 2 'Manage Hysteria 1 accounts (UDP)'
  item 3 'Manage Hysteria 2 accounts (UDP)'
  item 4 'Manage WireGuard accounts (UDP)'
  item 5 'Manage OpenVPN accounts (OpenVPN3)'
  item 6 'Manage ZiVPN accounts (UDP)'
  item 7 'Manage Xray accounts (VLESS / VMess / Trojan / Shadowsocks)'
  item 8 'View active connections'
  item 9 'Service control (start / stop / restart)'
  item 10 'Create HomeTunnel backup'
  item 11 'System utilities (BBR / Netflix)'
  item 12 'Advanced settings (domain / obfuscation)'
  item 13 'Reboot server'
  item 14 'Configure optional protocols (Slipstream / MasterDNS / ICMP)'
  item 15 'Home Tunnel app details (connection summary)'
  printf '  [%b00%b] %bExit%b\n' "$RED" "$NC" "$BOLD" "$NC"
  echo
  read_menu_option choice '  ► Select an option: ' || exit 0
  case "$choice" in
    1) ssh_menu ;;
    2) hysteria1_menu ;;
    3) hysteria2_menu ;;
    4) wireguard_menu ;;
    5) openvpn_menu ;;
    6) zivpn_menu ;;
    7) bash "$script_dir/xray-menu.sh" ;;
    8) bash "$script_dir/maintenance-v6.sh" monitor; pause ;;
    9) maintenance_menu ;;
    10) bash "$script_dir/maintenance-v6.sh" backup; pause ;;
    11) utilities_menu ;;
    12) settings_menu ;;
    13) read -r -p 'Reboot the server now? [y/N] ' confirm; [[ "$confirm" =~ ^[Yy]$ ]] && reboot ;;
    14) optional_protocols_menu ;;
    15) home_tunnel_app_summary; pause ;;
    0) exit 0 ;;
    *) echo 'Invalid option.'; sleep 1 ;;
  esac
done
