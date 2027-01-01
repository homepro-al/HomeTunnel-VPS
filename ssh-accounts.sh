#!/usr/bin/env bash
set -euo pipefail

state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
# Serialize the complete read/modify/render transaction, including expiry jobs.
[[ $EUID -eq 0 ]] || { echo 'run as root' >&2; exit 1; }
install -d -m 700 "$state_dir"
exec 9>"$state_dir/.ssh-accounts.lock"
flock -w 30 9 || { echo 'Account store is busy; retry shortly.' >&2; exit 1; }

store="$state_dir/ssh-users.json"
action="${1:-}"
user="${2:-}"
days="${3:-}"

if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
  RED=$'\033[1;31m'; GREEN=$'\033[1;32m'; YELLOW=$'\033[1;33m'; CYAN=$'\033[1;36m'; WHITE=$'\033[1;37m'; BOLD=$'\033[1m'; NC=$'\033[0m'
else
  RED= GREEN= YELLOW= CYAN= WHITE= BOLD= NC=
fi

die() { echo "v6 SSH accounts: $*" >&2; exit 1; }
[[ "${EUID}" -eq 0 ]] || die "run as root"
command -v jq >/dev/null 2>&1 || die "jq is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"
install -d -m 700 "$state_dir"
[[ -s "$store" ]] || printf '[]\n' > "$store"
jq -e 'type == "array"' "$store" >/dev/null || die "invalid managed SSH account store"

valid_user() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,31}$ ]]; }
account_uid_by_name() {
  # Numeric login names must never fall back to a different account's UID.
  python3 - "$1" <<'PYUSER'
import pwd, sys
try:
    print(pwd.getpwnam(sys.argv[1]).pw_uid)
except KeyError:
    sys.exit(3)
PYUSER
}
create_system_account() {
  local name="$1"
  local -a flags=()
  valid_user "$name" || return 1
  [[ $name != [0-9]* && $name != *[A-Z]* ]] || flags+=(--badname)
  useradd "${flags[@]}" -m -s /bin/bash "$name"
}
valid_days() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }
valid_ipv4() {
  local value="$1" IFS=. octet
  read -r -a octets <<<"$value"
  [[ ${#octets[@]} -eq 4 ]] || return 1
  for octet in "${octets[@]}"; do
    [[ "$octet" =~ ^[0-9]{1,3}$ ]] && ((10#$octet <= 255)) || return 1
  done
}
slowdns_public_ipv4() {
  local candidate
  candidate="$(curl -4fsS --connect-timeout 3 --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  if valid_ipv4 "$candidate"; then printf '%s' "$candidate"; return; fi
  candidate="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {for (i=1;i<=NF;i++) if ($i == "src") {print $(i+1); exit}}')"
  if valid_ipv4 "$candidate"; then printf '%s' "$candidate"; return; fi
  printf 'Not detected'
}
commit() { local temp; temp="$(mktemp "$state_dir/.ssh-users.XXXXXX")"; printf '%s\n' "$1" > "$temp"; chmod 600 "$temp"; mv -f "$temp" "$store"; }
managed() { jq -e --arg name "$1" '.[] | select(.name == $name)' "$store" >/dev/null; }

retire_app_credentials() {
  [[ -s /etc/hometunnel-app-auth/devices.json || -e /etc/ssh/hometunnel-app-keys/"$1" ]] || return 0
  local helper
  helper="$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/app-ssh-auth.py"
  [[ -f "$helper" ]] || { echo 'App credential manager is missing; account deletion stopped.' >&2; return 1; }
  python3 "$helper" purge "$1" --from-account-manager
}
delete_system_account() {
  local name="$1" account_uid attempt
  valid_user "$name" || { echo 'Invalid managed username.' >&2; return 1; }
  account_uid="$(account_uid_by_name "$name")" || {
    local lookup_status=$?
    if [[ $lookup_status -eq 3 ]]; then retire_app_credentials "$name"; return $?; fi
    return 1
  }
  [[ $account_uid =~ ^[0-9]+$ ]] || return 1
  # Never terminate root or system-account processes, even if metadata is damaged.
  ((account_uid >= 1000 && account_uid != 65534)) || { echo 'Refusing to delete a system account.' >&2; return 1; }
  command -v pkill >/dev/null && command -v pgrep >/dev/null || { echo 'procps is required to close account sessions.' >&2; return 1; }
  # Disable new logins before closing this account's existing sessions.
  usermod -L "$name" || return 1
  chage -E 0 "$name" || return 1
  retire_app_credentials "$name" || return 1
  pkill -TERM -u "$account_uid" 2>/dev/null || true
  for attempt in {1..20}; do
    pgrep -u "$account_uid" >/dev/null || break
    sleep 0.1
  done
  if pgrep -u "$account_uid" >/dev/null; then
    pkill -KILL -u "$account_uid" 2>/dev/null || true
    sleep 0.1
  fi
  userdel -r "$name"
}

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
limits_helper="$script_dir/user-limits.sh"

ensure_limit_daemons() {
  [[ -f "$limits_helper" ]] || { echo 'v6 SSH limits: helper missing; limits not applied' >&2; return 1; }
  bash "$limits_helper" install >/dev/null
}
apply_user_limits() {
  local name="$1" dev="$2" gb="$3" speed="$4"
  ensure_limit_daemons || return 0
  bash "$limits_helper" set-limits "$name" "$dev" "$gb" "$speed"
}
clear_user_limits() {
  [[ -f "$limits_helper" ]] || return 0
  bash "$limits_helper" remove-user "$1" >/dev/null 2>&1 || :
}
prompt_user_limits() {
  local input
  local def_dev="${cur_dev:-1}" def_gb="${cur_gb:-5}" def_speed="${cur_speed:-0}"
  read -r -p "Device limit for $1 [$def_dev]: " input
  device_limit="${input:-$def_dev}"; [[ $device_limit =~ ^[0-9]+$ ]] && ((device_limit >= 1)) || device_limit=$def_dev
  read -r -p "Data quota in GB for $1 [$def_gb]: " input
  quota_gb="${input:-$def_gb}"; [[ $quota_gb =~ ^[0-9]+([.][0-9]+)?$ ]] || quota_gb=$def_gb
  read -r -p "Speed limit in Mbps for $1 (0 = unlimited) [$def_speed]: " input
  speed_mbps="${input:-$def_speed}"; [[ $speed_mbps =~ ^[0-9]+$ ]] || speed_mbps=$def_speed
}
# The account lock also serializes certificate metadata writers.
typed_store="$(python3 "$script_dir/ssh-account-types.py" "$store")" || die 'cannot safely determine account types'
certificate_account() { jq -e --arg name "$1" '.[] | select(.name == $name and .accountType == "certificate")' <<<"$typed_store" >/dev/null; }
account_rows() { jq --arg kind "$1" '[.[] | select(.accountType == $kind)]' <<<"$typed_store"; }

case "$action" in
  list) account_rows password | jq -r '.[] | [.name, .expiresAt] | @tsv'; exit 0 ;;
  list-certificate) account_rows certificate | jq -r '.[] | [.name, .expiresAt] | @tsv'; exit 0 ;;
  choose-delete|choose-delete-certificate)
    kind=password; delete_action=delete
    if [[ $action == choose-delete-certificate ]]; then kind=certificate; delete_action=delete-certificate; fi
    mapfile -t names < <(account_rows "$kind" | jq -r '.[].name')
    ((${#names[@]})) || die "no managed $kind accounts"
    for index in "${!names[@]}"; do printf '  [%02d] %s\n' "$((index+1))" "${names[$index]}"; done
    printf '  [00] Back\n'
    read -r -p '  ► Select account: ' selection || exit 0
    [[ $selection =~ ^[0-9]{1,9}$ ]] || { echo 'Invalid selection. Returning to SSH menu.'; exit 0; }
    selection=$((10#$selection))
    ((selection == 0)) && exit 0
    ((selection >= 1 && selection <= ${#names[@]})) || { echo 'Invalid selection. Returning to SSH menu.'; exit 0; }
    if [[ $delete_action == delete-certificate ]]; then
      read -r -p 'Delete certificate account and ALL its identities on this VPS? [y/N] ' confirm || exit 0
      [[ $confirm =~ ^[Yy]$ ]] || exit 0
    fi
    exec "$0" "$delete_action" "${names[$((selection-1))]}"
    ;;
  create|create-certificate|renew|renew-certificate|delete|delete-certificate|limits|cleanup) ;;
  *) die "unsupported action (use create, renew, delete, limits, list, choose-delete, certificate variants, or cleanup)" ;;
esac

if [[ "$action" == "cleanup" ]]; then
  today="$(date -u +%F)"
  while IFS= read -r expired; do
    if delete_system_account "$expired"; then
      clear_user_limits "$expired"
      commit "$(jq --arg name "$expired" '[.[] | select(.name != $name)]' "$store")"
    else
      echo "Could not delete expired account $expired; retained its managed record." >&2
    fi
  done < <(jq -r --arg today "$today" '.[] | select(.expiresAt < $today) | .name' "$store")
  exit 0
fi

valid_user "$user" || die "invalid username"
case "$action" in
  renew|delete) if certificate_account "$user"; then die 'certificate account: use App Certificate Accounts; ordinary SSH management cannot modify it'; fi ;;
  renew-certificate|delete-certificate) certificate_account "$user" || die 'not a certificate account; use SSH Account Management' ;;
esac
case "$action" in
  create|create-certificate)
    valid_days "$days" || die "days must be a positive integer"
    if [[ $action == create ]]; then
      reserved_kind="$(python3 "$script_dir/ssh-account-types.py" "$store" --name "$user")" || die 'cannot safely determine account type'
      [[ $reserved_kind != certificate ]] || die 'name belongs to a certificate identity; use App Certificate Accounts'
    fi
    managed "$user" && die "account already managed by v6"
    adopt_existing=0
    if account_uid_by_name "$user" >/dev/null; then
      existing_uid="$(account_uid_by_name "$user")"
      if (( existing_uid < 1000 )) || [[ "$user" == root || "$user" == ubuntu ]]; then
        die "a system Linux user named $user already exists"
      fi
      read -r -p "Linux user '$user' already exists. Reset its password and adopt it with limits? [y/N] " adopt_confirm
      [[ $adopt_confirm =~ ^[Yy]$ ]] || die "a Linux user with this name already exists (creation cancelled)"
      adopt_existing=1
    else
      lookup_status=$?
      [[ $lookup_status -eq 3 ]] || die "Linux account lookup failed"
    fi
    if [[ $action == create-certificate ]]; then
      password="$(openssl rand -hex 48)"
    else
      read -r -p "Password for $user: " password
    fi
    [[ -n "$password" ]] || die "empty passwords are not allowed"
    expiry="$(date -u -d "+$days days" +%F)"
    hash="$(printf '%s' "$password" | openssl passwd -6 -stdin)"
    if (( adopt_existing == 0 )); then create_system_account "$user"; fi
    if ! usermod -p "$hash" "$user" || ! chage -E "$expiry" "$user"; then
      if (( adopt_existing == 0 )); then userdel -r "$user" || true; fi
      die "account creation failed and was rolled back"
    fi
    passwd -u "$user" >/dev/null 2>&1 || :
    account_type=password; [[ $action != create-certificate ]] || account_type=certificate
    if [[ $action == create ]]; then
      prompt_user_limits "$user"
      record="$(jq -n --arg name "$user" --arg expiry "$expiry" --arg kind "$account_type" \
        --arg dev "$device_limit" --arg gb "$quota_gb" --arg speed "$speed_mbps" \
        '{name:$name,expiresAt:$expiry,accountType:$kind,deviceLimit:$dev,quotaGb:$gb,speedMbps:$speed}')"
    else
      record="$(jq -n --arg name "$user" --arg expiry "$expiry" --arg kind "$account_type" \
        '{name:$name,expiresAt:$expiry,accountType:$kind}')"
    fi
    commit "$(jq --argjson rec "$record" '. + [$rec]' "$store")"
    if [[ $action == create ]]; then
      ensure_limit_daemons || echo 'Warning: limit daemons could not be started; run option 06 -> 06 later.' >&2
      bash "$limits_helper" remove-user "$user" >/dev/null 2>&1 || :
      apply_user_limits "$user" "$device_limit" "$quota_gb" "$speed_mbps" || echo 'Warning: limits could not be applied.' >&2
      all_proto_report="$(bash "$limits_helper" create-all "$user" "$days" 2>&1 || true)"
    fi
    if [[ $action == create-certificate ]]; then
      unset password hash
      echo "Created certificate account identity: $user (no customer password)."
      exit 0
    fi
    domain="$(jq -r '.primaryDomain // empty' "$state_dir/routes.json")"
    slowdns_ns='Not configured'; [[ -r "$state_dir/service-options.env" ]] && source "$state_dir/service-options.env" && slowdns_ns="${V6_SLOWDNS_NS:-$slowdns_ns}"
    slowdns_ip="$(slowdns_public_ipv4)"
    printf '\n%b══════════════════════════════════════════════════════════════%b\n' "$GREEN" "$NC"
    printf '                   %bACCOUNT CREATED SUCCESSFULLY%b\n' "$BOLD" "$NC"
    printf '%b══════════════════════════════════════════════════════════════%b\n' "$GREEN" "$NC"
    printf '  %bDomain/Host%b: %b%s%b\n' "$WHITE" "$NC" "$YELLOW" "$domain" "$NC"
    printf '  %bUsername%b   : %b%s%b\n' "$WHITE" "$NC" "$YELLOW" "$user" "$NC"
    printf '  %bPassword%b   : %b%s%b\n' "$WHITE" "$NC" "$YELLOW" "$password" "$NC"
    printf '  %bExpiry%b     : %b%s%b\n' "$WHITE" "$NC" "$YELLOW" "$expiry" "$NC"
    printf '  %bDevice limit%b: %s   %bData quota%b: %s GB   %bSpeed%b: %s Mbps\n' \
      "$WHITE" "$NC" "$device_limit" "$WHITE" "$NC" "$quota_gb" "$WHITE" "$NC" "${speed_mbps:-0}"
    printf '%b--------------------------------------------------------------%b\n' "$CYAN" "$NC"
    printf '  SSH Port   : 22, 143\n  Dropbear   : 143 (local)\n  SSL/TLS    : 443\n  SSL/WS     : 443\n  WebSocket  : 80, 8080, 8880, 2082, 2086\n  SlowDNS    : 53/UDP\n  UDP Custom : 50001-65535 (UDP)\n  SocksIP UDP: 1195-3999 (UDP)\n'
    if [[ -s "$state_dir/hcr.env" ]] || systemctl cat hometunnel-hcr.service >/dev/null 2>&1; then
      HCR_PORT=8881
      if [[ -s "$state_dir/hcr.env" ]]; then
        source "$state_dir/hcr.env"
      else
        detected_port="$(systemctl cat hometunnel-hcr.service 2>/dev/null | sed -nE 's/.*--listen :([0-9]+).*/\1/p' | head -n 1)"
        HCR_PORT="${detected_port:-8881}"
      fi
      printf '  HCR NTLS   : %s:%s (HTTP Custom HCR)\n' "$slowdns_ip" "$HCR_PORT"
    fi
    if [[ -s "$state_dir/hcr-tls.env" ]] || systemctl cat hometunnel-hcr-tls.service >/dev/null 2>&1; then
      HCR_TLS_PORT=8444
      if [[ -s "$state_dir/hcr-tls.env" ]]; then
        source "$state_dir/hcr-tls.env"
      else
        detected_port="$(systemctl cat hometunnel-hcr-tls.service 2>/dev/null | sed -nE 's/.*--listen :([0-9]+).*/\1/p' | head -n 1)"
        HCR_TLS_PORT="${detected_port:-8444}"
      fi
      printf '  HCR TLS    : %s:%s (HTTP Custom HCR)\n' "$domain" "$HCR_TLS_PORT"
    fi
    printf '%b--------------------------------------------------------------%b\n' "$CYAN" "$NC"
    printf '  %bPayload HTTP:%b\n  %bGET / HTTP/1.1[crlf]Host: %s[crlf]Connection: Upgrade[crlf]Upgrade: websocket[crlf][crlf]%b\n\n' "$BOLD" "$NC" "$YELLOW" "$domain" "$NC"
    printf '  %bPayload Enhanced:%b\n  %bGET / HTTP/1.1[crlf]Host: bug.com[crlf][crlf]PATCH / HTTP/1.1[crlf]Host: %s[crlf]Connection: Upgrade[crlf]Upgrade: websocket[crlf][crlf]%b\n' "$BOLD" "$NC" "$YELLOW" "$domain" "$NC"
    printf '%b--------------------------------------------------------------%b\n' "$CYAN" "$NC"
    python3 "$script_dir/account-protocol-details.py" --state-dir "$state_dir" --ip "$slowdns_ip" --ns "$slowdns_ns" --auth password
    printf '%b--------------------------------------------------------------%b\n' "$CYAN" "$NC"
    printf '%bALL-PROTOCOL ACCOUNTS%b\n' "$BOLD" "$NC"
    printf '%s\n' "${all_proto_report:-  Note: create-all returned no output; run: bash $limits_helper create-all $user $days}"
    printf '%b══════════════════════════════════════════════════════════════%b\n' "$GREEN" "$NC"
    unset password hash
    ;;
  renew|renew-certificate)
    valid_days "$days" || die "days must be a positive integer"
    managed "$user" || die "account is not v6-managed"
    today="$(date -u +%F)"; current="$(jq -r --arg name "$user" '.[] | select(.name == $name) | .expiresAt' "$store")"
    base="$today"; [[ "$current" > "$today" ]] && base="$current"
    expiry="$(date -u -d "$base +$days days" +%F)"
    chage -E "$expiry" "$user"
    commit "$(jq --arg name "$user" --arg expiry "$expiry" 'map(if .name == $name then .expiresAt=$expiry else . end)' "$store")"
    ensure_limit_daemons || :
    bash "$limits_helper" reset-data "$user" || echo 'Warning: could not reset used data.' >&2
    ;;
  delete|delete-certificate)
    managed "$user" || die "account is not v6-managed"
    delete_system_account "$user" || die "could not delete account; its managed record was retained"
    clear_user_limits "$user"
    bash "$limits_helper" remove-all "$user" >/dev/null 2>&1 || :
    commit "$(jq --arg name "$user" '[.[] | select(.name != $name)]' "$store")"
    ;;
  limits)
    managed "$user" || die "account is not v6-managed"
    if certificate_account "$user"; then die 'certificate account: use App Certificate Accounts'; fi
    cur_dev= cur_gb= cur_speed=
    cur_dev="$(jq -r --arg name "$user" '.[] | select(.name == $name) | .deviceLimit // "1"' "$store")"
    cur_gb="$(jq -r --arg name "$user" '.[] | select(.name == $name) | .quotaGb // "5"' "$store")"
    cur_speed="$(jq -r --arg name "$user" '.[] | select(.name == $name) | .speedMbps // "0"' "$store")"
    printf 'Current limits for %s: devices=%s, quota=%s GB, speed=%s Mbps\n' "$user" "$cur_dev" "$cur_gb" "$cur_speed"
    prompt_user_limits "$user"
    ensure_limit_daemons || :
    apply_user_limits "$user" "$device_limit" "$quota_gb" "$speed_mbps" || die 'could not apply user limits'
    commit "$(jq --arg name "$user" --arg dev "$device_limit" --arg gb "$quota_gb" --arg speed "$speed_mbps" \
      'map(if .name == $name then .deviceLimit=$dev | .quotaGb=$gb | .speedMbps=$speed else . end)' "$store")"
    echo "Limits updated for $user."
    read -r -p 'Reset used data to 0 MB? [y/N] ' reset_used
    if [[ "$reset_used" =~ ^[Yy]$ ]]; then
      bash "$limits_helper" reset-data "$user" || echo 'Warning: could not reset used data.' >&2
    fi
    ;;
esac
case "$action" in
  renew-certificate|delete-certificate) echo "Certificate account ${action%-certificate} completed: $user" ;;
  create) ;;
  *) echo "SSH account $action completed: $user" ;;
esac
