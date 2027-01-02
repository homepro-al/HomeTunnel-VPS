#!/usr/bin/env bash
set -euo pipefail
state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Serialize the complete read/modify/render transaction, including expiry jobs.
[[ $EUID -eq 0 ]] || { echo 'run as root' >&2; exit 1; }
install -d -m 700 "$state_dir"
exec 9>"$state_dir/.openvpn-accounts.lock"
flock -w 30 9 || { echo 'Account store is busy; retry shortly.' >&2; exit 1; }

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/ui-v6.sh"
store="$state_dir/openvpn-users.json"
clients=/etc/openvpn/clients
die() { echo "v6 OpenVPN: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die 'run as root'
command -v jq >/dev/null || die 'install jq'
action="${1:-}"; name="${2:-}"
valid() { [[ "$1" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]; }
fastdns_label() { printf 'fd-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-24)"; }
commit() { local tmp; tmp="$(mktemp "$state_dir/.openvpn.XXXXXX")"; printf '%s\n' "$1" > "$tmp"; chmod 600 "$tmp"; mv "$tmp" "$store"; }
[[ -f "$store" ]] || die 'run openvpn-install.sh first'
install -d -m 700 "$clients"
# Expiry selection may have happened before this transaction acquired its lock.
if [[ ${V6_DELETE_EXPIRED_ONLY:-0} == 1 && ${1:-} == delete ]]; then
  jq -e --arg value "${2:-}" --arg today "$(date -u +%F)" '.[] | select(.name == $value and .expiresAt < $today)' "$store" >/dev/null || exit 0
fi
case "$action" in
  create)
    days="${3:-}"; valid "$name" || die 'invalid username'; [[ "$days" =~ ^[1-9][0-9]{0,3}$ ]] || die 'invalid days'
    [[ ! -s "$state_dir/fastdns.json" || "$days" -le 3650 ]] || die 'FastDNS certificate validity is limited to 3650 days'
    jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null && die 'account exists'
    read -rp 'Password: ' password
    expiry="$(date -u -d "+$days days" +%F)"; hash="$(openssl passwd -6 "$password")"
    fastdns_cert=''; fastdns_profile="$clients/$name-fastdns.ovpn"
    if [[ -s "$state_dir/fastdns.json" ]]; then
      # The certificate manager uses the same account lock. Drop it while the
      # managed certificate transaction runs, then recheck the username.
      flock -u 9
      [[ -s "$state_dir/openvpn-certificate-service.json" ]] || V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" enable
      fastdns_cert="$(V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" create-fastdns "$(fastdns_label "$name")" "$days" "$fastdns_profile")"
      flock -w 30 9 || die 'Account store is busy; FastDNS profile was created, retry account creation after inspection.'
      if jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null; then
        flock -u 9
        V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" delete-fastdns "$(fastdns_label "$name")" || true
        flock -w 30 9 || die 'Account store is busy after cleaning up the duplicate FastDNS profile.'
        die 'account exists'
      fi
    fi
    commit "$(jq --arg n "$name" --arg h "$hash" --arg e "$expiry" '. + [{name:$n,passwordHash:$h,expiresAt:$e}]' "$store")"
    V6_STATE_DIR="$state_dir" bash "$(dirname -- "${BASH_SOURCE[0]}")/user-limits.sh" set-cred "$name" openvpn "$password" >/dev/null 2>&1 || :
    cat > "$clients/$name-udp.ovpn" <<EOF
client
dev tun
proto udp
remote ${V6_DOMAIN:?set V6_DOMAIN} 1194
nobind
remote-cert-tls server
auth-user-pass
<ca>
$(cat /etc/openvpn/easy-rsa/pki/ca.crt)
</ca>
<tls-auth>
$(grep -v '^#' /etc/openvpn/tls-crypt.key)
</tls-auth>
key-direction 1
EOF
    sed 's/^proto udp$/proto tcp-client/; s/ 1194$/ 1194/' "$clients/$name-udp.ovpn" > "$clients/$name-tcp.ovpn"
    cp "$clients/$name-tcp.ovpn" "$clients/$name-tunnelguard.ovpn"
    chmod 600 "$clients/$name-"*.ovpn
    ui_success_title 'OPENVPN ACCOUNT CREATED'; ui_kv 'Host' "${V6_DOMAIN:?set V6_DOMAIN}"; ui_kv 'Username' "$name"; ui_kv 'Password' "$password"; ui_kv 'Expiry' "$expiry"; ui_rule; printf '  UDP/TCP: 1194 | SSL Direct/Payload: 8433\n  BShield WS: 80, 8080, 8880 path /openvpn\n  Universal profile: /etc/openvpn/client-template.ovpn\n'; [[ -n "$fastdns_cert" ]] && printf '  FastDNS certificate-only profile: %s\n' "$fastdns_profile"; ui_rule
    if [[ -s "$state_dir/fastdns.json" ]]; then bash "$(dirname -- "${BASH_SOURCE[0]}")/fastdns-manage.sh" details; fi; if [[ -s "$state_dir/udpx.json" ]]; then bash "$(dirname -- "${BASH_SOURCE[0]}")/udpx-manage.sh" details; fi
    unset password
    echo "Per-account profiles: $clients/$name-{udp,tcp}.ovpn"
    [[ -z "$fastdns_cert" ]] || echo "FastDNS profile: $fastdns_profile" ;;
  renew)
    days="${3:-}"; [[ "$days" =~ ^[1-9][0-9]{0,3}$ ]] || die 'invalid days'
    [[ ! -s "$state_dir/fastdns.json" || "$days" -le 3650 ]] || die 'FastDNS certificate validity is limited to 3650 days'
    jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null || die 'account not found'
    fastdns_profile="$clients/$name-fastdns.ovpn"
    if [[ -s "$state_dir/fastdns.json" ]]; then
      flock -u 9
      if [[ ! -s "$state_dir/openvpn-certificate-service.json" ]]; then
        V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" enable
      fi
      if [[ -s "$fastdns_profile" ]]; then
        V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" renew-fastdns "$(fastdns_label "$name")" "$days" "$fastdns_profile"
      else
        V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" ensure-fastdns "$(fastdns_label "$name")" "$days" "$fastdns_profile"
      fi
      flock -w 30 9 || die 'Account store is busy; FastDNS certificate renewed, retry OpenVPN renewal after inspection.'
      jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null || die 'account was removed during renewal'
    fi
    today="$(date -u +%F)"; current="$(jq -r --arg n "$name" '.[] | select(.name == $n) | .expiresAt' "$store")"; base="$today"; [[ "$current" > "$today" ]] && base="$current"; expiry="$(date -u -d "$base +$days days" +%F)"
    commit "$(jq --arg n "$name" --arg e "$expiry" 'map(if .name == $n then .expiresAt = $e else . end)' "$store")" ;;
  reset-password)
    valid "$name" || die 'invalid username'; jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null || die 'account not found'
    read -r -p 'New password: ' password; [[ -n "$password" ]] || die 'empty passwords are not allowed'
    hash="$(openssl passwd -6 "$password")"; commit "$(jq --arg n "$name" --arg h "$hash" 'map(if .name == $n then .passwordHash = $h else . end)' "$store")"
    V6_STATE_DIR="$state_dir" bash "$(dirname -- "${BASH_SOURCE[0]}")/user-limits.sh" set-cred "$name" openvpn "$password" >/dev/null 2>&1 || :
    printf 'OpenVPN password reset\nUsername: %s\nPassword: %s\n' "$name" "$password"; unset password hash ;;
  delete)
    jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null || die 'account not found'
    if [[ -s "$state_dir/openvpn-certificate-service.json" ]]; then
      flock -u 9
      V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" delete-fastdns "$(fastdns_label "$name")"
      flock -w 30 9 || die 'Account store is busy; FastDNS certificate revoked, retry account deletion.'
      jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null || die 'account was removed during deletion'
    fi
    commit "$(jq --arg n "$name" 'map(select(.name != $n))' "$store")"; rm -f "$clients/$name-"*.ovpn ;;
  list) jq -r '.[] | [.name,.expiresAt] | @tsv' "$store" | ui_table NAME,EXPIRES ;;
  profile)
    profile_type="${3:-udp}"
    [[ "$profile_type" =~ ^(udp|tcp|tunnelguard|fastdns)$ ]] || die 'profile type must be udp, tcp, tunnelguard or fastdns'
    cat "$clients/$name-$profile_type.ovpn" ;;
  fastdns-profile)
    days="${3:-}"; [[ "$days" =~ ^[1-9][0-9]{0,3}$ ]] || die 'invalid days'
    [[ "$days" -le 3650 ]] || die 'FastDNS certificate validity is limited to 3650 days'
    jq -e --arg n "$name" '.[] | select(.name == $n)' "$store" >/dev/null || die 'account not found'
    [[ -s "$state_dir/fastdns.json" ]] || die 'install FastDNS first'
    fastdns_profile="$clients/$name-fastdns.ovpn"
    flock -u 9
    [[ -s "$state_dir/openvpn-certificate-service.json" ]] || V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" enable
    V6_STATE_DIR="$state_dir" bash "$script_dir/openvpn-certificates.sh" ensure-fastdns "$(fastdns_label "$name")" "$days" "$fastdns_profile"
    flock -w 30 9 || die 'Account store is busy; FastDNS profile is ready, retry after inspection.'
    echo "FastDNS profile: $fastdns_profile" ;;
  generator) printf '═══ OPENVPN GENERATOR DETAILS ═══\nHost: %s\nUDP/TCP: 1194\nSSL Direct / Payload: 8433\nBShield WS: 80, 8080, 8880 path /openvpn\nAuthentication: %s\n' "${V6_DOMAIN:-$(jq -r '.primaryDomain' "$state_dir/routes.json")}" "$(if [[ -s "$state_dir/openvpn-certificate-service.json" ]]; then printf 'password or unique client certificate (OpenVPN menu11)'; else printf 'username and password'; fi)"; if [[ -s "$state_dir/fastdns.json" ]]; then bash "$script_dir/fastdns-manage.sh" details; echo 'FastDNS OpenVPN profiles use client certificates and require no username/password.'; fi; if [[ -s "$state_dir/udpx.json" ]]; then bash "$script_dir/udpx-manage.sh" details; fi ;;
  cleanup) today="$(date -u +%F)"; mapfile -t expired < <(jq -r --arg d "$today" '.[] | select(.expiresAt < $d) | .name' "$store"); for name in "${expired[@]}"; do [[ -n "$name" ]] && "$0" delete "$name"; done; echo "Removed ${#expired[@]} expired OpenVPN account(s)." ;;
  *) die 'usage: openvpn-accounts.sh {create NAME DAYS|renew NAME DAYS|reset-password NAME|delete NAME|list|profile NAME [udp|tcp|tunnelguard|fastdns]|fastdns-profile NAME DAYS|generator|cleanup}' ;;
esac
