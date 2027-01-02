#!/usr/bin/env bash
# HomeTunnel extras: per-SSH-user device, data quota and speed limits + live banner.
# Keeps databases at /etc/ssh-limit/*.db so an existing Home VPN Manager setup carries over.
set -uo pipefail

LIMIT_DB="${HT_LIMIT_DB:-/etc/ssh-limit/user_limits.db}"
DATA_DB="${HT_DATA_DB:-/etc/ssh-limit/user_data_limits.db}"
SPEED_DB="${HT_SPEED_DB:-/etc/ssh-limit/user_speed_limits.db}"
BIN_DIR=/usr/local/bin
UNIT_DIR=/etc/systemd/system

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'; CYAN=$'\033[0;36m'; PLAIN=$'\033[0m'
[[ -t 1 ]] || { RED=; GREEN=; YELLOW=; CYAN=; PLAIN=; }

ensure_dbs() {
  mkdir -p /etc/ssh-limit
  touch "$LIMIT_DB" "$DATA_DB" "$SPEED_DB"
  chmod 644 "$LIMIT_DB" "$DATA_DB" "$SPEED_DB"
}
valid_user() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,31}$ ]]; }
system_user() {
  local uid shell
  valid_user "$1" || return 1
  # Internal service accounts (e.g. hometunnel-dns-dispatch, hometunnel-fastdns,
  # hometunnel-udpx) are not VPN users even when their UID is >= 1000.
  [[ $1 != hometunnel-* ]] || return 1
  uid="$(id -u "$1" 2>/dev/null || echo 0)"
  [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 && uid != 65534 )) || return 1
  shell="$(getent passwd "$1" 2>/dev/null | awk -F: '{print $7}')"
  [[ -n "$shell" && "$shell" != */nologin && "$shell" != */false ]]
}
db_field() { awk -F: -v u="$1" -v f="$2" '$1 == u {print $f; exit}' "$3" 2>/dev/null; }
db_put() {
  local db="$1" user="$2" line="$3" tmp
  valid_user "$user" || return 1
  ensure_dbs
  tmp="$(mktemp "${db}.XXXXXX")" || return 1
  awk -F: -v u="$user" '$1 != u' "$db" > "$tmp" 2>/dev/null || :
  printf '%s\n' "$line" >> "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$db"
}
db_del() {
  local db="$1" user="$2" tmp
  valid_user "$user" || return 1
  [[ -f "$db" ]] || return 0
  tmp="$(mktemp "${db}.XXXXXX")" || return 1
  awk -F: -v u="$user" '$1 != u' "$db" > "$tmp" 2>/dev/null || :
  chmod 644 "$tmp"
  mv -f "$tmp" "$db"
}
user_list() {
  ensure_dbs
  awk -F: '$1 != "" && $1 != "root" && $1 != "ubuntu" && $1 != "nobody" {print $1}' "$DATA_DB" 2>/dev/null | sort -u
}
list_all_users() {
  local u out=()
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    system_user "$u" || continue
    out+=("$u")
  done <<< "$({ awk -F: '$1 != "" {print $1}' "$DATA_DB" 2>/dev/null; getent passwd | awk -F: '$3 >= 1000 && $3 != 65534 {print $1}'; } | sort -u)"
  (( ${#out[@]} )) && printf '%s\n' "${out[@]}"
}
expire_date() {
  local u="$1" raw
  raw="$(chage -l "$u" 2>/dev/null | awk -F: '/Account expires/ {gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2}')"
  if [[ -n "$raw" && "$raw" != "never" ]]; then date -d "$raw" '+%b %d, %Y' 2>/dev/null || printf '%s' "$raw"; else echo 'Lifetime'; fi
}
speed_text() {
  local s
  s="$(db_field "$1" 2 "$SPEED_DB")"
  if [[ -z "$s" || "$s" == "0" ]]; then echo 'Unlimited'; else echo "${s}M"; fi
}
used_mb_of() { local b; b="$(db_field "$1" 3 "$DATA_DB")"; [[ "$b" =~ ^[0-9]+$ ]] || b=0; echo "$(( b / 1048576 ))"; }

# Active SSH session PIDs for a user: two independent sources, deduplicated.
# (1) /proc: user-owned OpenSSH "[net]" processes and top user-owned processes
#     under a dropbear/sshd ancestor (Dropbear setuid()+exec shell).
# (2) journal: authenticated root dropbear/sshd connection PIDs, which is how
#     HTTP Injector / direct-tcpip tunnels appear when no shell is ever spawned.
#     A journal PID is only accepted while /proc/$pid/comm is still dropbear/sshd
#     AND the process owns a live established TCP socket, so recycled PIDs from
#     old logins are never counted or killed.
proc_uid() {
  local line
  while IFS= read -r line; do
    [[ $line == Uid:* ]] || continue
    set -- ${line#Uid:}
    printf '%s' "${1:-0}"
    return 0
  done < "$1/status" 2>/dev/null
  printf '0'
}
stat_fields() {
  local st
  st="$(cat "$1/stat" 2>/dev/null)" || return 1
  st="${st##*) }"
  set -- $st
  STAT_STATE="${1:-}"; STAT_PPID="${2:-}"
}
ancestor_is_ssh() {
  local ppid="$1" depth=0 pcomm
  while (( depth < 6 )) && [[ "$ppid" =~ ^[0-9]+$ && "$ppid" -gt 1 ]]; do
    pcomm="$(cat "/proc/$ppid/comm" 2>/dev/null)"
    [[ $pcomm == dropbear || $pcomm == sshd ]] && return 0
    stat_fields "/proc/$ppid" || return 1
    ppid="$STAT_PPID"
    (( depth++ ))
  done
  return 1
}
pid_has_established_tcp() {
  local pid="$1" fd target ino inodes='' tcpfile idx la ra st txq tm ret uid to inode
  for fd in /proc/"$pid"/fd/*; do
    target="$(readlink "$fd" 2>/dev/null)" || continue
    [[ $target == socket:\[*\] ]] || continue
    ino="${target#socket:\[}"; ino="${ino%\]}"
    inodes+="$ino"$'\n'
  done
  [[ -n "$inodes" ]] || return 1
  for tcpfile in /proc/net/tcp /proc/net/tcp6; do
    [[ -r "$tcpfile" ]] || continue
    while read -r idx la ra st txq tm ret uid to inode _; do
      [[ "$st" == 01 && "$ra" != 00000000:0000 ]] || continue
      [[ $'\n'"$inodes"$'\n' == *$'\n'"$inode"$'\n'* ]] && return 0
    done < "$tcpfile"
  done
  return 1
}
journal_units() {
  JOURNAL_UNITS=()
  local u
  for u in dropbear hometunnel-v6-dropbear ssh hometunnel-v6-ssh-backend; do
    systemctl cat "$u" >/dev/null 2>&1 && JOURNAL_UNITS+=(-u "$u")
  done
  (( ${#JOURNAL_UNITS[@]} )) || JOURNAL_UNITS=(-u ssh)
}
journal_session_pids() {
  local user="$1" pid line lc lu pids=() auth_lines
  local cache=/tmp/.ht_journal_auth_cache now mtime tmp
  now="$(date +%s)"
  mtime="$(stat -c %Y "$cache" 2>/dev/null || echo 0)"
  if [[ -f "$cache" ]] && (( now - mtime < 6 )); then
    auth_lines="$(cat "$cache" 2>/dev/null || true)"
  else
    journal_units
    auth_lines="$(journalctl "${JOURNAL_UNITS[@]}" -n 3000 --no-pager -o short-iso 2>/dev/null \
      | tail -n 1000)"
    tmp="$cache.tmp.$$"
    printf '%s\n' "$auth_lines" > "$tmp" && mv -f "$tmp" "$cache" || rm -f "$tmp"
  fi
  while IFS= read -r line; do
    lc="${line,,}"; lu="${user,,}"
    case "$lc" in
      *"password auth succeeded for '$lu'"*|*"accepted password for $lu "*|*"accepted publickey for $lu "*|*"accepted password for $lu"|*"accepted publickey for $lu") ;;
      *) continue ;;
    esac
    [[ $line =~ (dropbear|sshd)\[([0-9]+)\]: ]] || continue
    pid="${BASH_REMATCH[2]}"
    [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" =~ ^(dropbear|sshd)$ ]] || continue
    stat_fields "/proc/$pid" || continue
    [[ "$STAT_STATE" != Z ]] || continue
    pid_has_established_tcp "$pid" || continue
    pids+=("$pid")
  done <<< "$auth_lines"
  (( ${#pids[@]} )) && printf '%s\n' "${pids[@]}"
  return 0
}
proc_session_pids() {
  local user="$1" uid path pid owner comm ppid powner
  uid="$(id -u "$user" 2>/dev/null || echo -1)"
  [[ "$uid" =~ ^[0-9]+$ && "$uid" != -1 ]] || return 0
  for path in /proc/[0-9]*; do
    [[ -r "$path/status" ]] || continue
    owner="$(proc_uid "$path")"
    [[ "$owner" == "$uid" ]] || continue
    stat_fields "$path" || continue
    [[ "$STAT_STATE" != Z ]] || continue
    comm="$(cat "$path/comm" 2>/dev/null)"
    if [[ $comm == sshd ]]; then
      pid="${path##*/}"
      printf '%s\n' "$pid"
      continue
    fi
    ppid="$STAT_PPID"
    [[ "$ppid" =~ ^[0-9]+$ ]] || continue
    powner="$(proc_uid "/proc/$ppid")"
    [[ "$powner" == "$uid" ]] && continue
    ancestor_is_ssh "$ppid" || continue
    pid="${path##*/}"
    printf '%s\n' "$pid"
  done
  return 0
}
session_pids() {
  local user="$1"
  { proc_session_pids "$user"; journal_session_pids "$user"; } | awk 'NF && !seen[$0]++'
}
refresh_sessions() {
  local u tmp
  [[ -f "$DATA_DB" ]] || return 0
  while IFS=: read -r u _; do
    [[ -n "$u" && "$u" != root && "$u" != ubuntu ]] || continue
    tmp="/tmp/.ht_sessions_$u.tmp.$$"
    session_pids "$u" > "$tmp" 2>/dev/null || :
    mv -f "$tmp" "/tmp/.ht_sessions_$u" 2>/dev/null || rm -f "$tmp"
  done < "$DATA_DB"
}
online_count() {
  local u="$1" n=0 pid
  while IFS= read -r pid; do [[ -n "$pid" ]] && (( n++ )); done <<< "$(session_pids "$u")"
  echo "$n"
}
quota_unlock() {
  local u="$1" lim used_mb status
  lim="$(db_field "$u" 2 "$DATA_DB")"; [[ "$lim" =~ ^[0-9]+$ ]] || lim=5120
  used_mb="$(used_mb_of "$u")"
  if (( used_mb < lim )); then
    status="$(passwd -S "$u" 2>/dev/null | awk '{print $2}')"
    [[ "$status" == "L" ]] && passwd -u "$u" >/dev/null 2>&1 || :
  fi
}

# --- Shared multi-protocol limits (SSH + WireGuard + OpenVPN + Xray + Hysteria + ZiVPN) ---
PROTO_STATE_DIR="${V6_STATE_DIR:-/etc/hometunnel-v6}"
LOCK_DB="${HT_LOCK_DB:-/etc/ssh-limit/user_locked.db}"
LIB_DIR=/usr/local/lib/hometunnel-v6

proto_locked() {
  [[ -f "$LOCK_DB" ]] && grep -Fxq -- "$1" "$LOCK_DB" 2>/dev/null
}
proto_lock_add() {
  local u="$1" tmp
  valid_user "$u" || return 1
  ensure_dbs
  proto_locked "$u" && return 0
  tmp="$(mktemp "${LOCK_DB}.XXXXXX")" || return 1
  [[ -f "$LOCK_DB" ]] && cat "$LOCK_DB" > "$tmp"
  printf '%s\n' "$u" >> "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$LOCK_DB"
  return 0
}
proto_lock_remove() {
  local u="$1" tmp
  [[ -f "$LOCK_DB" ]] || return 0
  tmp="$(mktemp "${LOCK_DB}.XXXXXX")" || return 1
  awk -v u="$u" 'NF && $1 != u' "$LOCK_DB" > "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$LOCK_DB"
  return 0
}
db_add_bytes() {
  local u="$1" delta="$2" cur lim nb tmp
  valid_user "$u" || return 0
  [[ "$delta" =~ ^[0-9]+$ ]] && (( delta > 0 )) || return 0
  exec 8>/etc/ssh-limit/.bytes.lock
  flock -w 5 8 || return 0
  cur="$(db_field "$u" 3 "$DATA_DB")"; [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
  lim="$(db_field "$u" 2 "$DATA_DB")"; [[ "$lim" =~ ^[0-9]+$ ]] || lim=5120
  nb=$(( cur + delta ))
  tmp="$(mktemp "${DATA_DB}.XXXXXX")" || { exec 8>&-; return 1; }
  awk -F: -v u="$u" -v l="$lim" -v b="$nb" '$1 == u {print u ":" l ":" b; next} {print}' "$DATA_DB" > "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$DATA_DB"
  exec 8>&-
  if (( nb / 1048576 >= lim )); then proto_lock_add "$u"; fi
  return 0
}
proto_renders() {
  local h cur
  [[ -f "$LOCK_DB" ]] || return 0
  h="$(sha256sum "$LOCK_DB" 2>/dev/null | awk '{print $1}')"
  [[ -n "$h" ]] || h=empty
  cur="$(cat /tmp/.ht_lock_hash 2>/dev/null || true)"
  [[ "$cur" == "$h" ]] && return 0
  printf '%s\n' "$h" > /tmp/.ht_lock_hash
  [[ -f "$PROTO_STATE_DIR/hysteria2-users.json" && -x /usr/local/libexec/hometunnel-v6-hysteria2-render ]] \
    && /usr/local/libexec/hometunnel-v6-hysteria2-render >/dev/null 2>&1 || :
  [[ -f "$PROTO_STATE_DIR/hysteria1-users.json" && -f "$LIB_DIR/hysteria1-render.sh" ]] \
    && bash "$LIB_DIR/hysteria1-render.sh" >/dev/null 2>&1 || :
  [[ -f "$PROTO_STATE_DIR/zivpn-users.json" && -x /usr/local/bin/zivpn ]] \
    && bash "$LIB_DIR/zivpn-accounts.sh" apply-locks >/dev/null 2>&1 || :
  [[ -f "$PROTO_STATE_DIR/wireguard-users.json" ]] && command -v wg >/dev/null 2>&1 \
    && bash "$LIB_DIR/wireguard-accounts.sh" apply-locks >/dev/null 2>&1 || :
  [[ -f "$PROTO_STATE_DIR/xray-users.json" && -f "$PROTO_STATE_DIR/xray-settings.json" ]] && {
    python3 "$LIB_DIR/xray-manager.py" render >/dev/null 2>&1 || :
    systemctl is-active --quiet hometunnel-xray.service 2>/dev/null && systemctl restart hometunnel-xray.service >/dev/null 2>&1 || :
  }
  return 0
}
proto_quota_sync() {
  local u lim used status
  [[ -f "$DATA_DB" ]] || return 0
  while IFS=: read -r u lim used; do
    [[ -n "$u" && "$u" != root && "$u" != ubuntu ]] || continue
    lim="${lim:-5120}"; used="${used:-0}"
    if (( used / 1048576 >= lim )); then
      proto_lock_add "$u"
      passwd -l "$u" </dev/null >/dev/null 2>&1 || :
    else
      proto_lock_remove "$u"
      status="$(passwd -S "$u" 2>/dev/null || true)"; status="${status#* }"; status="${status%% *}"
      [[ "$status" == "L" ]] && passwd -u "$u" </dev/null >/dev/null 2>&1 || :
    fi
  done < "$DATA_DB"
  proto_renders
}
proto_wg_pub2user() {
  local row pub name
  [[ -f "$PROTO_STATE_DIR/wireguard-users.json" ]] || return 0
  while IFS= read -r row; do
    pub="$(jq -r '.publicKey // empty' <<< "$row" 2>/dev/null)"
    name="$(jq -r '.name // empty' <<< "$row" 2>/dev/null)"
    [[ -n "$pub" && -n "$name" ]] && printf '%s:%s\n' "$pub" "$name"
  done < <(jq -c '.[]' "$PROTO_STATE_DIR/wireguard-users.json" 2>/dev/null)
}
proto_collect_wg() {
  local state=/tmp/.ht_wg_last pub u rx tx old old_rx old_tx delta sum=0
  command -v wg >/dev/null 2>&1 || { echo 0; return; }
  systemctl is-active --quiet wg-quick@wg0 2>/dev/null || { echo 0; return; }
  [[ -f "$PROTO_STATE_DIR/wireguard-users.json" ]] || { echo 0; return; }
  declare -A PUB2USER=()
  while IFS=: read -r pub u; do [[ -n "$pub" ]] && PUB2USER["$pub"]="$u"; done < <(proto_wg_pub2user)
  : > "$state.new"
  while read -r pub rx tx; do
    [[ "$pub" =~ ^[A-Za-z0-9+/=]+$ ]] || continue
    printf '%s:%s:%s\n' "$pub" "$rx" "$tx" >> "$state.new"
    u="${PUB2USER[$pub]:-}"
    [[ -n "$u" ]] || continue
    old="$(awk -F: -v p="$pub" '$1 == p {print $2 ":" $3; exit}' "$state" 2>/dev/null)"
    [[ "$old" == *:* ]] || old="0:0"
    old_rx="${old%%:*}"; old_tx="${old##*:}"
    [[ "$old_rx" =~ ^[0-9]+$ ]] || old_rx=0
    [[ "$old_tx" =~ ^[0-9]+$ ]] || old_tx=0
    [[ "$rx" =~ ^[0-9]+$ ]] || rx=$old_rx
    [[ "$tx" =~ ^[0-9]+$ ]] || tx=$old_tx
    delta=$(( (rx - old_rx) + (tx - old_tx) ))
    if (( delta > 0 )); then
      db_add_bytes "$u" "$delta"
      sum=$(( sum + delta ))
    fi
  done < <(wg show wg0 transfer 2>/dev/null)
  mv -f "$state.new" "$state"
  echo "$sum"
}
proto_ovpn_status_file() {
  local f
  for f in /var/log/openvpn/hometunnel-status.log /var/log/openvpn/server-status.log; do
    [[ -f "$f" ]] && { printf '%s\n' "$f"; return 0; }
  done
  return 0
}
proto_tls_auth_key_text() {
  [[ -f /etc/openvpn/tls-crypt.key ]] || return 1
  grep -v '^#' /etc/openvpn/tls-crypt.key | sed '/^[[:space:]]*$/d'
}
proto_tls_crypt_hash() {
  proto_tls_auth_key_text | sha256sum | awk '{print $1}'
}
proto_ensure_app_profile() {
  local u="$1" fd="/etc/openvpn/clients/$1-fastdns.ovpn" app="/etc/openvpn/clients/$1-app.ovpn"
  local state="${PROTO_STATE_DIR:-/etc/hometunnel-v6}"
  local domain="${V6_DOMAIN:-$(jq -r '.primaryDomain // empty' "$state/routes.json" 2>/dev/null || true)}"
  [[ -n "$domain" ]] || domain="$(awk '/^remote /{print $2;exit}' /etc/openvpn/client-template.ovpn 2>/dev/null || true)"
  [[ -f "$fd" ]] || return 1
  grep -q '^<cert>$' "$fd" && grep -q '^<key>$' "$fd" || return 1
  local sed_args=(-e 's/^proto udp$/proto tcp-client/'
                  -e "s|^remote .*|remote ${domain:-zivpn.homevpnpro.shop} 1194|"
                  -e '/^remote-cert-tls server$/a auth-user-pass')
  if grep -q '^auth ' "$fd"; then
    sed_args+=(-e 's/^auth .*/auth SHA1/')
  else
    sed_args+=(-e '/^data-ciphers/a auth SHA1')
  fi
  sed "${sed_args[@]}" "$fd" > "$app.new" || { rm -f "$app.new"; return 1; }
  python3 - "$app.new" <<'PY' || { rm -f "$app.new"; return 1; }
import re, sys
path = sys.argv[1]
profile = open(path).read()
key = '\n'.join(l for l in open('/etc/openvpn/tls-crypt.key').read().splitlines()
                if l.strip() and not l.lstrip().startswith('#'))
block = '<tls-auth>\n' + key + '\n</tls-auth>\nkey-direction 1'
profile = re.sub(r'(?s)<tls-crypt>.*?</tls-crypt>', block, profile)
profile = re.sub(r'(?s)<tls-auth>.*?</tls-auth>\s*(?:key-direction [01]\s*)?', '', profile)
profile = profile.rstrip() + '\n' + block + '\n'
open(path, 'w').write(profile)
PY
  local keyhash profilehash
  keyhash="$(proto_tls_crypt_hash)"
  profilehash="$(awk '/^<tls-auth>/{f=1;next}/^<\/tls-auth>/{f=0}f' "$app.new" | sed '/^[[:space:]]*$/d' | sha256sum | awk '{print $1}')"
  if [[ -z "$keyhash" || "$keyhash" != "$profilehash" ]]; then
    rm -f "$app.new"
    return 1
  fi
  chmod 600 "$app.new"
  mv -f "$app.new" "$app"
}
proto_migrate_tls_auth() {
  local keyhash conf f
  keyhash="$(proto_tls_crypt_hash)" || { echo 'Missing /etc/openvpn/tls-crypt.key' >&2; return 1; }
  for conf in /etc/openvpn/server/hometunnel-tcp.conf /etc/openvpn/server/hometunnel-udp.conf; do
    [[ -f "$conf" ]] || continue
    sed -i -e 's|^tls-crypt /etc/openvpn/tls-crypt.key$|tls-auth /etc/openvpn/tls-crypt.key 0|' \
           -e 's|^tls-auth /etc/openvpn/tls-crypt.key [01]$|tls-auth /etc/openvpn/tls-crypt.key 0|' "$conf"
    if grep -q '^auth ' "$conf"; then
      sed -i 's/^auth .*/auth SHA1/' "$conf"
    else
      sed -i '/^tls-auth /a auth SHA1' "$conf"
    fi
  done
  python3 - "$keyhash" <<'PY'
import glob, re, sys
key = '\n'.join(l for l in open('/etc/openvpn/tls-crypt.key').read().splitlines()
                if l.strip() and not l.lstrip().startswith('#'))
block = '<tls-auth>\n' + key + '\n</tls-auth>\nkey-direction 1'
paths = ['/etc/openvpn/client-template.ovpn'] + glob.glob('/etc/openvpn/clients/*.ovpn')
for path in paths:
    try:
        s = open(path).read()
    except OSError:
        continue
    if '<tls-crypt>' not in s and '<tls-auth>' not in s:
        continue
    s = re.sub(r'(?s)<tls-crypt>.*?</tls-crypt>', block, s)
    s = re.sub(r'(?s)<tls-auth>.*?</tls-auth>\s*(?:key-direction [01]\s*)?', '', s)
    s = s.rstrip() + '\n' + block + '\n'
    open(path, 'w').write(s)
PY
  systemctl restart hometunnel-openvpn-tcp hometunnel-openvpn-udp 2>/dev/null || true
  echo "OpenVPN tls-auth migration complete. TLS key SHA256: $keyhash"
  echo "Re-import the regenerated <user>-app.ovpn in the app (Direct TCP 1194)."
}
proto_collect_ovpn() {
  local status hdr idx val cn rx tx old old_rx old_tx delta sum=0 cols line
  status="$(proto_ovpn_status_file)"
  [[ -n "$status" ]] || { echo 0; return; }
  hdr="$(grep -m1 '^HEADER,CLIENT_LIST,' "$status" 2>/dev/null || true)"
  [[ -n "$hdr" ]] || { echo 0; return; }
  local cn_col=-1 rx_col=-1 tx_col=-1
  idx=1
  IFS=, read -ra cols <<< "$hdr"
  for val in "${cols[@]:1}"; do
    case "$val" in
      'Common Name') cn_col=$idx ;;
      'Bytes Received') rx_col=$idx ;;
      'Bytes Sent') tx_col=$idx ;;
    esac
    (( idx++ ))
  done
  (( cn_col > 0 && rx_col > 0 && tx_col > 0 )) || { echo 0; return; }
  : > /tmp/.ht_ovpn_last.new
  while IFS= read -r line; do
    [[ "$line" == CLIENT_LIST,* ]] || continue
    IFS=, read -ra cols <<< "$line"
    cn="${cols[$cn_col]:-}"; rx="${cols[$rx_col]:-0}"; tx="${cols[$tx_col]:-0}"
    valid_user "$cn" || continue
    [[ "$rx" =~ ^[0-9]+$ ]] || rx=0
    [[ "$tx" =~ ^[0-9]+$ ]] || tx=0
    printf '%s:%s:%s\n' "$cn" "$rx" "$tx" >> /tmp/.ht_ovpn_last.new
    old="$(awk -F: -v u="$cn" '$1 == u {print $2 ":" $3; exit}' /tmp/.ht_ovpn_last 2>/dev/null)"
    [[ "$old" == *:* ]] || old="0:0"
    old_rx="${old%%:*}"; old_tx="${old##*:}"
    [[ "$old_rx" =~ ^[0-9]+$ ]] || old_rx=0
    [[ "$old_tx" =~ ^[0-9]+$ ]] || old_tx=0
    delta=$(( (rx - old_rx) + (tx - old_tx) ))
    if (( delta > 0 )); then
      db_add_bytes "$cn" "$delta"
      sum=$(( sum + delta ))
    fi
  done < "$status"
  mv -f /tmp/.ht_ovpn_last.new /tmp/.ht_ovpn_last
  echo "$sum"
}
proto_collect_xray() {
  local access="$PROTO_STATE_DIR/xray-access.log" off_file=/tmp/.ht_xray_off sum=0 off=0 size out u b
  [[ -f "$access" ]] || { echo 0; return; }
  size="$(stat -c %s "$access" 2>/dev/null || echo 0)"
  off="$(cat "$off_file" 2>/dev/null || true)"
  [[ "$off" =~ ^[0-9]+$ ]] || off=0
  (( size < off )) && off=0
  (( size == off )) && { echo 0; return; }
  out="$(tail -c "+$((off + 1))" "$access" 2>/dev/null | python3 -c '
import sys, json, re, collections
tot = collections.Counter()
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        m = re.search(r"email: ([A-Za-z0-9_-]+).*?up: (\d+).*?down: (\d+)", line)
        if m:
            tot[m.group(1)] += int(m.group(2)) + int(m.group(3))
        continue
    email = d.get("email")
    up = d.get("up")
    down = d.get("down")
    if email and (up is not None or down is not None):
        try:
            tot[email] += int(up or 0) + int(down or 0)
            continue
        except Exception:
            pass
    text = str(d.get("msg") or line)
    m = re.search(r"email: ([A-Za-z0-9_-]+).*?up: (\d+).*?down: (\d+)", text)
    if m:
        tot[m.group(1)] += int(m.group(2)) + int(m.group(3))
for u, b in tot.items():
    print("%s:%s" % (u, b))
' 2>/dev/null)"
  echo "$size" > "$off_file"
  while IFS=: read -r u b; do
    valid_user "$u" || continue
    db_add_bytes "$u" "$b"
    sum=$(( sum + b ))
  done <<< "$out"
  echo "$sum"
}
proto_active_users() {
  local u out=() row pub name cn cols line secs
  for u in $(user_list); do
    (( $(online_count "$u") > 0 )) && out+=("$u")
  done
  if command -v wg >/dev/null 2>&1 && systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
    declare -A PUB2USER=()
    while IFS=: read -r pub u; do [[ -n "$pub" ]] && PUB2USER["$pub"]="$u"; done < <(proto_wg_pub2user)
    while read -r pub secs; do
      [[ "$secs" =~ ^[0-9]+$ ]] && (( secs < 180 )) || continue
      u="${PUB2USER[$pub]:-}"
      [[ -n "$u" ]] && out+=("$u")
    done < <(wg show wg0 latest-handshakes 2>/dev/null)
  fi
  local status; status="$(proto_ovpn_status_file)"
  if [[ -n "$status" ]]; then
    while IFS=, read -r line; do
      [[ "$line" == CLIENT_LIST,* ]] || continue
      cn="${line#CLIENT_LIST,}"
      cn="${cn%%,*}"
      valid_user "$cn" && out+=("$cn")
    done < "$status"
  fi
  (( ${#out[@]} )) && printf '%s\n' "${out[@]}" | awk 'NF && !seen[$0]++'
  return 0
}
proto_collect_nic() {
  local ssh_delta="${1:-0}" measured="${2:-0}" iface rx tx total last delta other active count u
  iface="$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -n1)"
  [[ -n "$iface" && -r "/sys/class/net/$iface/statistics/rx_bytes" ]] || return 0
  rx="$(cat "/sys/class/net/$iface/statistics/rx_bytes" 2>/dev/null || echo 0)"
  tx="$(cat "/sys/class/net/$iface/statistics/tx_bytes" 2>/dev/null || echo 0)"
  total=$(( ${rx:-0} + ${tx:-0} ))
  last="$(cat /tmp/.ht_nic_last 2>/dev/null || true)"
  echo "$total" > /tmp/.ht_nic_last
  [[ "$last" =~ ^[0-9]+$ ]] || last="$total"
  (( total > last )) || return 0
  delta=$(( total - last ))
  other=$(( delta - ssh_delta - measured ))
  (( other > 0 )) || return 0
  # Attribute unclassified traffic (Hysteria 1/2, ZiVPN, etc.) only when a
  # single user is active, so multiple users never get each other's usage.
  active="$(proto_active_users)"
  count="$(grep -c . <<< "$active" 2>/dev/null || echo 0)"
  if (( count == 1 )); then
    u="$(head -n1 <<< "$active")"
    db_add_bytes "$u" "$other"
  fi
}
proto_collect() {
  local ssh_delta="${1:-0}" d1 d2 d3 measured
  d1="$(proto_collect_wg)"; [[ "$d1" =~ ^[0-9]+$ ]] || d1=0
  d2="$(proto_collect_ovpn)"; [[ "$d2" =~ ^[0-9]+$ ]] || d2=0
  d3="$(proto_collect_xray)"; [[ "$d3" =~ ^[0-9]+$ ]] || d3=0
  measured=$(( d1 + d2 + d3 ))
  proto_collect_nic "$ssh_delta" "$measured"
  proto_quota_sync
}
proto_status() {
  local u="$1" store label field file
  printf '  PROTOCOL STATUS for %s:\n' "${u:-<none>}"
  for pair in \
    "wireguard-users.json:WireGuard:name" \
    "openvpn-users.json:OpenVPN:name" \
    "hysteria1-users.json:Hysteria1:name" \
    "hysteria2-users.json:Hysteria2:name" \
    "zivpn-users.json:ZiVPN:password" \
    "xray-users.json:Xray:__nested__"; do
    store="${pair%%:*}"; label="${pair#*:}"; label="${label%%:*}"
    field="${pair##*:}"
    file="$PROTO_STATE_DIR/$store"
    [[ -f "$file" ]] || { printf '  %-12s account=no (store missing)\n' "$label"; continue; }
    if [[ "$field" == __nested__ ]]; then
      grep -Fq "\"$u\"" "$file" && printf '  %-12s account=yes\n' "$label" || printf '  %-12s account=no\n' "$label"
    elif jq -e --arg u="$u" --arg f="$field" 'any(.[]; .[$f] == $u)' "$file" >/dev/null 2>&1 \
      || grep -Eq "\"$field\"[[:space:]]*:[[:space:]]*\"$u\"" "$file"; then
      printf '  %-12s account=yes\n' "$label"
    else
      printf '  %-12s account=no\n' "$label"
    fi
  done
  printf '  %-12s locked=%s\n' 'QuotaGate' "$(proto_locked "$u" && echo yes || echo no)"
}
proto_wg_pub2ip() {
  local row pub ip
  [[ -f "$PROTO_STATE_DIR/wireguard-users.json" ]] || return 0
  while IFS= read -r row; do
    pub="$(jq -r '.publicKey // empty' <<< "$row" 2>/dev/null)"
    ip="$(jq -r '.ip // empty' <<< "$row" 2>/dev/null)"
    [[ -n "$pub" && -n "$ip" ]] && printf '%s:%s\n' "$pub" "$ip"
  done < <(jq -c '.[]' "$PROTO_STATE_DIR/wireguard-users.json" 2>/dev/null)
}
proto_device_enforce() {
  local u="$1" max_dev="$2" state=/tmp/.ht_wg_pruned pub secs u2 ip cnt=0
  command -v wg >/dev/null 2>&1 || return 0
  systemctl is-active --quiet wg-quick@wg0 2>/dev/null || return 0
  [[ -f "$PROTO_STATE_DIR/wireguard-users.json" ]] || return 0
  declare -A PUB2USER=() PUB2IP=()
  while IFS=: read -r pub u2; do [[ -n "$pub" ]] && PUB2USER["$pub"]="$u2"; done < <(proto_wg_pub2user)
  while IFS=: read -r pub ip; do [[ -n "$pub" ]] && PUB2IP["$pub"]="$ip"; done < <(proto_wg_pub2ip)
  local active=() item sorted=()
  while read -r pub secs; do
    [[ "$secs" =~ ^[0-9]+$ ]] && (( secs < 180 )) || continue
    [[ "${PUB2USER[$pub]:-}" == "$u" ]] && active+=("$pub:$secs")
  done < <(wg show wg0 latest-handshakes 2>/dev/null)
  local old_pruned="" np=""
  [[ -f "$state" ]] && old_pruned="$(cat "$state" 2>/dev/null)"
  cnt=${#active[@]}
  if (( cnt > max_dev )); then
    while IFS= read -r item; do sorted+=("$item"); done <<< "$(printf '%s\n' "${active[@]}" | sort -t: -k2,2nr)"
    for (( i = max_dev; i < ${#sorted[@]}; i++ )); do
      pub="${sorted[$i]%%:*}"
      wg set wg0 peer "$pub" remove >/dev/null 2>&1 || :
      np+="$pub"$'\n'
    done
  elif [[ -n "$old_pruned" ]] && (( cnt < max_dev )); then
    while IFS= read -r pub; do
      [[ -n "$pub" && -n "${PUB2IP[$pub]:-}" ]] || continue
      wg set wg0 peer "$pub" allowed-ips "${PUB2IP[$pub]}/32" >/dev/null 2>&1 || :
    done <<< "$old_pruned"
    np=""
  else
    np="$old_pruned"
  fi
  printf '%s\n' "$np" > "$state"
  return 0
}
proto_online_total() {
  local u="$1" n ssh_n=0 pub secs u2 cn status line count=0
  ssh_n="$(online_count "$u")"
  [[ "$ssh_n" =~ ^[0-9]+$ ]] || ssh_n=0
  count=$ssh_n
  if command -v wg >/dev/null 2>&1 && systemctl is-active --quiet wg-quick@wg0 2>/dev/null; then
    declare -A PUB2USER=()
    while IFS=: read -r pub u2; do [[ -n "$pub" ]] && PUB2USER["$pub"]="$u2"; done < <(proto_wg_pub2user)
    while read -r pub secs; do
      [[ "$secs" =~ ^[0-9]+$ ]] && (( secs < 180 )) || continue
      [[ "${PUB2USER[$pub]:-}" == "$u" ]] && (( count++ ))
    done < <(wg show wg0 latest-handshakes 2>/dev/null)
  fi
  status="$(proto_ovpn_status_file)"
  if [[ -n "$status" ]]; then
    while IFS=, read -r line; do
      [[ "$line" == CLIENT_LIST,* ]] || continue
      cn="${line#CLIENT_LIST,}"; cn="${cn%%,*}"
      [[ "$cn" == "$u" ]] && (( count++ ))
    done < "$status"
  fi
  echo "$count"
}
proto_sync_user() {
  local u="$1" lim q s
  valid_user "$u" || { echo 'invalid username' >&2; return 1; }
  ensure_dbs
  lim="$(db_field "$u" 2 "$LIMIT_DB")"
  q="$(db_field "$u" 2 "$DATA_DB")"
  s="$(db_field "$u" 2 "$SPEED_DB")"
  [[ "$lim" =~ ^[0-9]+$ ]] || { db_put "$LIMIT_DB" "$u" "$u:1"; lim=1; }
  [[ "$q" =~ ^[0-9]+$ ]] || { db_put "$DATA_DB" "$u" "$u:5120:0"; q=5120; }
  [[ "$s" =~ ^[0-9]+$ ]] || db_put "$SPEED_DB" "$u" "$u:0"
  proto_quota_sync
  update_banner "$u"
  proto_status "$u"
}
proto_enable_logs() {
  local f changed=0 name unit=/etc/systemd/system/hometunnel-xray.service
  mkdir -p /var/log/openvpn
  for f in /etc/openvpn/server/hometunnel-tcp.conf /etc/openvpn/server/hometunnel-udp.conf; do
    [[ -f "$f" ]] || continue
    if ! grep -q '^status /var/log/openvpn/hometunnel-status.log' "$f"; then
      printf '\nstatus /var/log/openvpn/hometunnel-status.log 10\n' >> "$f"
      changed=1
    fi
  done
  if (( changed )); then
    for name in hometunnel-tcp hometunnel-udp; do
      systemctl is-active --quiet "openvpn-server@$name" 2>/dev/null \
        && systemctl try-restart "openvpn-server@$name" >/dev/null 2>&1 || :
    done
  fi
  if [[ -f "$unit" ]] && ! grep -q '^ReadWritePaths=/etc/hometunnel-v6' "$unit"; then
    sed -i '/^\[Service\]/a ReadWritePaths=/etc/hometunnel-v6' "$unit"
    systemctl daemon-reload >/dev/null 2>&1 || :
    systemctl is-active --quiet hometunnel-xray.service 2>/dev/null \
      && systemctl try-restart hometunnel-xray.service >/dev/null 2>&1 || :
  fi
}

proto_cred_set() {
  local state="$1" u="$2" proto="$3" val="$4" tmp
  [[ -n "$val" ]] || return 0
  [[ -f "$state/protocol-credentials.json" ]] || printf '{}\n' > "$state/protocol-credentials.json"
  chmod 600 "$state/protocol-credentials.json"
  tmp="$(mktemp "$state/.cred.XXXXXX")"
  if jq --arg u "$u" --arg p "$proto" --arg v "$val" '.[$u] = ((.[$u] // {}) + {($p): $v})' \
      "$state/protocol-credentials.json" > "$tmp"; then
    mv -f "$tmp" "$state/protocol-credentials.json"
  else
    rm -f "$tmp"
  fi
}
proto_cred_get() {
  local state="$1" u="$2" proto="$3"
  [[ -f "$state/protocol-credentials.json" ]] || return 0
  jq -r --arg u "$u" --arg p "$proto" '.[$u][$p] // empty' "$state/protocol-credentials.json" 2>/dev/null || :
}
proto_head() {
  local rule='--------------------------------------------------------------'
  printf '\n%s\n' "$rule"
  printf '%s\n' "$1"
  printf '%s\n' "$rule"
}
# Show every installed protocol's connection details for one user, one block each.
proto_show_all() {
  local u="$1" state="$PROTO_STATE_DIR" domain line pass obfs cfg shown=0
  valid_user "$u" || { echo 'invalid username' >&2; return 1; }
  domain="${V6_DOMAIN:-$(jq -r '.primaryDomain // empty' "$state/routes.json" 2>/dev/null || true)}"
  echo '=============================================================='
  echo " ALL-PROTOCOL INFO : $u"
  echo '=============================================================='
  echo " Shared limits : $(db_field "$u" 2 "$LIMIT_DB") device(s), $(awk -v b="$(db_field "$u" 2 "$DATA_DB")" 'BEGIN {printf "%.2f", b/1024}') GB, $(speed_text "$u")"
  if [[ -f "$state/hysteria2-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/hysteria2-users.json" >/dev/null 2>&1; then
    proto_head '[1] HYSTERIA 2  (UDP 443)'
    shown=1
    echo "  Host : ${domain:-<domain>}"
    line="$(cat "/etc/hysteria2/clients/$u.uri" 2>/dev/null || true)"
    [[ -z "$line" ]] && line="$(bash "$LIB_DIR/hysteria2-accounts.sh" uri "$u" 2>/dev/null || true)"
    echo "  URI  : $line"
  fi
  if [[ -f "$state/hysteria1-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/hysteria1-users.json" >/dev/null 2>&1; then
    proto_head '[2] HYSTERIA 1  (UDP 20000-50000)'
    shown=1
    pass="$(jq -r --arg n "$u" '.[] | select(.name == $n) | .password // empty' "$state/hysteria1-users.json" 2>/dev/null || true)"
    [[ -z "$pass" ]] && pass="$(proto_cred_get "$state" "$u" hysteria1)"
    obfs="$(jq -r '.inbounds[0].obfs // empty' /etc/hysteria1/config.json 2>/dev/null || true)"
    echo "  Host : ${domain:-<domain>}"
    echo "  Auth : $pass"
    echo "  Obfs : ${obfs:-${V6_HYSTERIA1_OBFS:-frEddxx}}"
  fi
  if [[ -f "$state/wireguard-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/wireguard-users.json" >/dev/null 2>&1; then
    proto_head '[3] WIREGUARD  (UDP)'
    shown=1
    echo "  Link   : $(bash "$LIB_DIR/wireguard-accounts.sh" link "$u" 2>/dev/null || true)"
    echo "  Config : /etc/wireguard/clients/$u.conf"
    [[ -f "/etc/wireguard/clients/$u.conf" ]] && grep -E '^(Address|DNS|Endpoint) = ' "/etc/wireguard/clients/$u.conf" | sed 's/^/  /'
  fi
  if [[ -f "$state/openvpn-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/openvpn-users.json" >/dev/null 2>&1; then
    proto_head '[4] OPENVPN  (UDP/TCP 1194)'
    shown=1
    pass="$(proto_cred_get "$state" "$u" openvpn)"
    echo "  Host        : ${domain:-<domain>}"
    echo "  Ports       : UDP 1194 / TCP 1194 | SSL Direct 8433 | BShield WS 80,8080,8880 /openvpn"
    echo "  Username    : $u"
    echo "  Password    : ${pass:-<use OpenVPN menu to reset password>}"
    echo "  Profiles    : /etc/openvpn/clients/$u-{udp,tcp,tunnelguard}.ovpn"
    echo "  Note        : Use the app profile below (embedded client cert + password, Direct TCP 1194). Use udp only for Direct UDP mode."
    [[ -f "/etc/openvpn/clients/$u-fastdns.ovpn" ]] && echo "  FastDNS     : /etc/openvpn/clients/$u-fastdns.ovpn (certificate-only)"
    echo "  Certificate : CA, client cert/key and tls-auth PEM certs are embedded inside the app profile; import the file directly."
    echo "  TLS key     : $(proto_tls_crypt_hash | cut -c1-16)... (imported profile's <tls-auth> must match)"
    local ovpn_profile="/etc/openvpn/clients/$u-app.ovpn"
    proto_ensure_app_profile "$u" || {
      ovpn_profile="/etc/openvpn/clients/$u-tcp.ovpn"
      [[ -f "$ovpn_profile" ]] || ovpn_profile="/etc/openvpn/clients/$u-udp.ovpn"
    }
    if [[ -f "$ovpn_profile" ]]; then
      echo '  ---- BEGIN '"$ovpn_profile"' ----'
      cat "$ovpn_profile"
      echo '  ---- END '"$ovpn_profile"' ----'
    fi
  fi
  if [[ -f "$state/xray-users.json" && -f "$state/xray-settings.json" ]] && \
     jq -e --arg n "$u" '[.[] | .[]? | select(.name == $n)] | length > 0' "$state/xray-users.json" >/dev/null 2>&1; then
    proto_head '[5] XRAY  (combined: VLESS / VMess / Trojan / Shadowsocks)'
    shown=1
    bash "$LIB_DIR/xray-accounts.sh" links combined "$u" 2>/dev/null || true
  fi
  if [[ -f "$state/zivpn-users.json" ]] && jq -e --arg p "$u" 'any(.[]; .password == $p)' "$state/zivpn-users.json" >/dev/null 2>&1; then
    proto_head '[6] ZIVPN / ZIUDP  (UDP 6000-19999, control 5667)'
    shown=1
    obfs="$(jq -r '.obfs // empty' /etc/zivpn/config.json 2>/dev/null || true)"
    echo "  Host     : ${domain:-<domain>}"
    echo "  Password : $u  (password ONLY - no separate username field)"
    echo "  Obfs     : ${obfs:-${V6_ZIVPN_OBFS:-hometunnel-zivpn}}"
  fi
  if (( shown == 0 )); then
    echo
    echo "  No protocol accounts found for '$u'."
    echo "  Create all protocols for this user with:"
    echo "    bash $LIB_DIR/user-limits.sh create-all $u 30"
  fi
  echo
  return 0
}
# True when the user has at least one account in any installed protocol store.
proto_has_any() {
  local u="$1" state="$PROTO_STATE_DIR"
  [[ -f "$state/hysteria2-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/hysteria2-users.json" >/dev/null 2>&1 && return 0
  [[ -f "$state/hysteria1-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/hysteria1-users.json" >/dev/null 2>&1 && return 0
  [[ -f "$state/wireguard-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/wireguard-users.json" >/dev/null 2>&1 && return 0
  [[ -f "$state/openvpn-users.json" ]] && jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/openvpn-users.json" >/dev/null 2>&1 && return 0
  [[ -f "$state/xray-users.json" && -f "$state/xray-settings.json" ]] && jq -e --arg n "$u" '[.[] | .[]? | select(.name == $n)] | length > 0' "$state/xray-users.json" >/dev/null 2>&1 && return 0
  [[ -f "$state/zivpn-users.json" ]] && jq -e --arg p "$u" 'any(.[]; .password == $p)' "$state/zivpn-users.json" >/dev/null 2>&1 && return 0
  return 1
}
proto_pick_show() {
  local u="$1"
  if proto_has_any "$u"; then
    proto_show_all "$u"
  else
    echo "  No protocol accounts yet for '$u'; creating all protocols..."
    create_all_protocols "$u" 30
  fi
}
# Interactive picker listing every known account across SSH + all protocols.
proto_show_all_menu() {
  local state="$PROTO_STATE_DIR" u name choose i=1 names=() list
  [[ -t 0 ]] || { echo 'Interactive menu requires a terminal.' >&2; return 1; }
  list="$(
    {
      [[ -f "$state/ssh-users.json" ]] && jq -r '.[] | select(.accountType != "certificate") | .name' "$state/ssh-users.json" 2>/dev/null
      for name in hysteria1 hysteria2 wireguard openvpn; do
        [[ -f "$state/${name}-users.json" ]] && jq -r '.[].name?' "$state/${name}-users.json" 2>/dev/null
      done
      [[ -f "$state/zivpn-users.json" ]] && jq -r '.[].password?' "$state/zivpn-users.json" 2>/dev/null
      [[ -f "$state/xray-users.json" ]] && jq -r '.[] | .[]? | .name?' "$state/xray-users.json" 2>/dev/null
    } | sed '/^$/d' | sort -u
  )"
  mapfile -t names <<< "$list"
  [[ ${#names[@]} -eq 1 && -z "${names[0]}" ]] && names=()
  if ((${#names[@]} == 0)); then echo 'No accounts found.'; return 0; fi
  echo '=============================================================='
  echo ' SELECT ACCOUNT TO SHOW ALL-PROTOCOL INFO'
  echo '=============================================================='
  for u in "${names[@]}"; do printf '  [%02d] %s\n' "$i" "$u"; ((i++)); done
  echo '  [00] Back'
  read -r -p '  ► Select account: ' choose || return 0
  if [[ "$choose" =~ ^[0-9]+$ ]]; then
    if ((10#$choose == 0)); then return 0; fi
    if ((10#$choose >= 1 && 10#$choose <= ${#names[@]})); then
      proto_pick_show "${names[$((10#$choose - 1))]}"
      return 0
    fi
  elif [[ -n "$choose" ]]; then
    proto_pick_show "$choose"
    return 0
  fi
  echo 'Invalid selection.'
}
# Create the same account name on every installed protocol, inheriting the
# shared limits. ZiVPN is password-only, so its password IS the username.
create_all_protocols() {
  local u="$1" days="${2:-30}" state="$PROTO_STATE_DIR" domain pass result
  valid_user "$u" || { echo 'invalid username' >&2; return 1; }
  [[ "$days" =~ ^[1-9][0-9]{0,3}$ ]] || days=30
  domain="${V6_DOMAIN:-$(jq -r '.primaryDomain // empty' "$state/routes.json" 2>/dev/null || true)}"
  [[ -n "$domain" ]] && export V6_DOMAIN="$domain"
  ensure_dbs
  proto_sync_user "$u" >/dev/null || echo 'Warning: limit sync failed; continuing.'
  echo "=== Creating all-protocol account: $u ($days days) ==="
  if [[ -f "$state/hysteria2-users.json" ]] && ! jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/hysteria2-users.json" >/dev/null 2>&1; then
    result="$(bash "$LIB_DIR/hysteria2-accounts.sh" create "$u" "$days" 2>&1)" \
      || echo "Warning: Hysteria 2 creation failed: $(printf '%s' "$result" | tail -n1)"
    unset result
  fi
  if [[ -f "$state/hysteria1-users.json" ]] && ! jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/hysteria1-users.json" >/dev/null 2>&1; then
    pass="$(openssl rand -hex 12 2>/dev/null || echo "${u}x1")"
    result="$(bash "$LIB_DIR/hysteria1-accounts.sh" create "$u" "$days" "$pass" 2>&1)" \
      && proto_cred_set "$state" "$u" hysteria1 "$pass" \
      || echo "Warning: Hysteria 1 creation failed: $(printf '%s' "$result" | tail -n1)"
    unset pass result
  fi
  if [[ -f "$state/wireguard-users.json" && -f /etc/wireguard/wg0.conf ]] && ! jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/wireguard-users.json" >/dev/null 2>&1; then
    result="$(bash "$LIB_DIR/wireguard-accounts.sh" create "$u" "$days" 2>&1)" \
      || echo "Warning: WireGuard creation failed: $(printf '%s' "$result" | tail -n1)"
    unset result
  fi
  if [[ -f "$state/openvpn-users.json" ]] && ! jq -e --arg n "$u" 'any(.[]; .name == $n)' "$state/openvpn-users.json" >/dev/null 2>&1; then
    pass="$(openssl rand -hex 12 2>/dev/null || echo "${u}ov")"
    result="$(printf '%s\n' "$pass" | bash "$LIB_DIR/openvpn-accounts.sh" create "$u" "$days" 2>&1)" \
      && proto_cred_set "$state" "$u" openvpn "$pass" \
      || echo "Warning: OpenVPN creation failed: $(printf '%s' "$result" | tail -n1)"
    unset pass result
  fi
  if [[ -f "$state/xray-users.json" && -f "$state/xray-settings.json" ]] && ! jq -e --arg n "$u" '[.[] | .[]? | select(.name == $n)] | length > 0' "$state/xray-users.json" >/dev/null 2>&1; then
    result="$(bash "$LIB_DIR/xray-accounts.sh" create combined "$u" "$days" 2>&1)" \
      || echo "Warning: Xray creation failed: $(printf '%s' "$result" | tail -n1)"
    unset result
  fi
  if [[ -f "$state/zivpn-users.json" ]] && ! jq -e --arg p "$u" 'any(.[]; .password == $p)' "$state/zivpn-users.json" >/dev/null 2>&1; then
    result="$(bash "$LIB_DIR/zivpn-accounts.sh" create "$u" "$days" 2>&1)" \
      || echo "Warning: ZiVPN creation failed: $(printf '%s' "$result" | tail -n1)"
    unset result
  fi
  update_banner "$u"
  proto_show_all "$u"
  return 0
}
remove_all_protocols() {
  local u="$1" state="$PROTO_STATE_DIR"
  valid_user "$u" || return 1
  db_del "$LIMIT_DB" "$u"
  db_del "$DATA_DB" "$u"
  db_del "$SPEED_DB" "$u"
  for name in hysteria2 hysteria1 wireguard openvpn zivpn; do
    [[ -f "$state/${name}-users.json" ]] || continue
    if [[ "$name" == zivpn ]]; then
      bash "$LIB_DIR/zivpn-accounts.sh" delete "$u" >/dev/null 2>&1 || :
    elif [[ "$name" == wireguard ]]; then
      bash "$LIB_DIR/wireguard-accounts.sh" delete "$u" >/dev/null 2>&1 || :
    else
      bash "$LIB_DIR/${name}-accounts.sh" delete "$u" >/dev/null 2>&1 || :
    fi
  done
  if [[ -f "$state/xray-users.json" && -f "$state/xray-settings.json" ]]; then
    bash "$LIB_DIR/xray-accounts.sh" delete combined "$u" >/dev/null 2>&1 || :
  fi
  proto_lock_remove "$u"
  [[ -f "$state/protocol-credentials.json" ]] && \
    jq --arg u "$u" 'del(.[$u])' "$state/protocol-credentials.json" > "$state/protocol-credentials.json.tmp" \
    && mv -f "$state/protocol-credentials.json.tmp" "$state/protocol-credentials.json" || :
  proto_quota_sync
  return 0
}
# Remove entries left behind in protocol stores/DBs for Linux users that no longer exist.
purge_orphans() {
  local state="$PROTO_STATE_DIR" u name removed=0 list
  list="$(
    {
      for name in hysteria1 hysteria2 wireguard openvpn; do
        [[ -f "$state/${name}-users.json" ]] && jq -r '.[].name?' "$state/${name}-users.json" 2>/dev/null
      done
      [[ -f "$state/zivpn-users.json" ]] && jq -r '.[].password?' "$state/zivpn-users.json" 2>/dev/null
      [[ -f "$state/xray-users.json" ]] && jq -r '.[] | .[]? | .name?' "$state/xray-users.json" 2>/dev/null
      [[ -f "$state/protocol-credentials.json" ]] && jq -r 'keys[]?' "$state/protocol-credentials.json" 2>/dev/null
      [[ -f "$LIMIT_DB" ]] && cut -d: -f1 "$LIMIT_DB"
      [[ -f "$DATA_DB" ]] && cut -d: -f1 "$DATA_DB"
      [[ -f "$SPEED_DB" ]] && cut -d: -f1 "$SPEED_DB"
    } | sed '/^$/d' | sort -u
  )"
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    valid_user "$u" || continue
    id -u "$u" >/dev/null 2>&1 && continue
    remove_all_protocols "$u" >/dev/null 2>&1 || :
    echo "Purged orphan account: $u"
    ((removed++))
  done <<< "$list"
  echo "Orphan cleanup complete: $removed removed."
}
update_banner() {
  local u="$1" dev_limit speed_limit user_data total_mb used_bytes exp_date calc_out
  valid_user "$u" || return 0
  system_user "$u" || return 0
  dev_limit="$(db_field "$u" 2 "$LIMIT_DB")"; [[ "$dev_limit" =~ ^[0-9]+$ ]] || dev_limit=1
  speed_limit="$(speed_text "$u")"
  user_data="$(awk -F: -v u="$u" '$1 == u {print; exit}' "$DATA_DB" 2>/dev/null)"
  total_mb="$(printf '%s' "$user_data" | cut -d: -f2)"; [[ "$total_mb" =~ ^[0-9]+$ ]] || total_mb=1024
  used_bytes="$(printf '%s' "$user_data" | cut -d: -f3)"; [[ "$used_bytes" =~ ^[0-9]+$ ]] || used_bytes=0
  exp_date="$(expire_date "$u")"
  calc_out="$(python3 -c '
import sys
b = int(sys.argv[1]); m = int(sys.argv[2])
u_mb = b / 1048576.0; u_gb = b / 1073741824.0
t_gb = m / 1024.0; r_mb = max(0.0, m - u_mb); r_gb = r_mb / 1024.0
print("%.1f|%.2f|%.1f|%.2f" % (u_mb, u_gb, t_gb, r_gb))' "$used_bytes" "$total_mb" 2>/dev/null)"
  local used_mb=0.0 used_gb=0.00 total_gb=1.0 rem_gb=1.00
  if [[ -n "$calc_out" ]]; then IFS='|' read -r used_mb used_gb total_gb rem_gb <<< "$calc_out"; fi
  local tmp_banner="/etc/issue.net.tmp.$$"
  cat > "$tmp_banner" << BANNER
<font color="#00FFCC">================================</font><br>
<font color="#FF9900"><b>★ PREMIUM SSH / VPN SERVER ★</b></font><br>
<font color="#00FFCC">================================</font><br>
<font color="#333333"><b>Username      : </b></font><font color="#009900"><b>$u</b></font><br>
<font color="#333333"><b>Device Limit  : </b></font><font color="#009900">$dev_limit Device(s)</font><br>
<font color="#333333"><b>Speed Limit   : </b></font><font color="#FF6600">$speed_limit</font><br>
<font color="#333333"><b>Used Data     : </b></font><font color="#FF0000">$used_mb MB ($used_gb GB)</font><br>
<font color="#333333"><b>Total Quota   : </b></font><font color="#0066FF">$total_gb GB</font><br>
<font color="#333333"><b>Remaining Data: </b></font><font color="#009900">$rem_gb GB</font><br>
<font color="#333333"><b>Expired Date  : </b></font><font color="#CC6600">$exp_date</font><br>
<font color="#00FFCC">================================</font>
BANNER
  chmod 644 "$tmp_banner"
  if [[ -f /etc/issue.net ]] && cmp -s "$tmp_banner" /etc/issue.net; then
    rm -f "$tmp_banner"
    return 0
  fi
  mv -f "$tmp_banner" /etc/issue.net
}

seed_defaults() {
  ensure_dbs
  local u d q s
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    system_user "$u" || continue
    d="$(db_field "$u" 2 "$LIMIT_DB")"; [[ "$d" =~ ^[0-9]+$ ]] || db_put "$LIMIT_DB" "$u" "$u:1"
    q="$(db_field "$u" 2 "$DATA_DB")"; [[ "$q" =~ ^[0-9]+$ ]] || db_put "$DATA_DB" "$u" "$u:5120:0"
    s="$(db_field "$u" 2 "$SPEED_DB")"; [[ "$s" =~ ^[0-9]+$ ]] || db_put "$SPEED_DB" "$u" "$u:0"
  done <<< "$(list_all_users)"
  return 0
}
configure_banner() {
  [[ $EUID -eq 0 ]] || return 1
  if ! grep -q 'PREMIUM SSH / VPN SERVER' /etc/issue.net 2>/dev/null; then
    cat > /etc/issue.net <<'DEFAULT'
<font color="#00FFCC">================================</font><br>
<font color="#FF9900"><b>★ PREMIUM SSH / VPN SERVER ★</b></font><br>
<font color="#00FFCC">================================</font>
DEFAULT
  fi
  chmod 644 /etc/issue.net
  mkdir -p /etc/ssh/sshd_config.d
  local sshd_dropin=/etc/ssh/sshd_config.d/99-hometunnel-banner.conf
  if [[ "$(cat "$sshd_dropin" 2>/dev/null)" != 'Banner /etc/issue.net' ]]; then
    printf 'Banner /etc/issue.net\n' > "$sshd_dropin"
    if systemctl is-active --quiet ssh 2>/dev/null; then
      sshd -t 2>/dev/null && systemctl reload ssh 2>/dev/null || :
    fi
  fi
  # Dedicated loopback OpenSSH backend (127.0.0.1:2222) used when the capacity
  # fix is active: it loads its own sshd_config and ignores sshd_config.d.
  local backend_conf=/etc/hometunnel-v6/sshd-backend.conf
  if [[ -f "$backend_conf" ]] && ! grep -Eq '^[[:space:]]*Banner[[:space:]]+/etc/issue.net([[:space:]]|$)' "$backend_conf"; then
    sed -i -E '/^[[:space:]]*Banner[[:space:]]/d' "$backend_conf" || :
    printf '\nBanner /etc/issue.net\n' >> "$backend_conf"
    if /usr/sbin/sshd -t -f "$backend_conf" 2>/dev/null; then
      systemctl restart hometunnel-v6-ssh-backend.service 2>/dev/null || :
    fi
  fi
  # Every Dropbear listener (every port / every unit) must pass -b /etc/issue.net,
  # because Dropbear sends the banner at TCP connect before password auth.
  local unit main_unit main_exec dropin expected
  while IFS= read -r unit; do
    [[ -n "$unit" && "$unit" != *@* ]] || continue
    main_unit="$(systemctl show -p FragmentPath --value "$unit" 2>/dev/null || true)"
    [[ -f "$main_unit" ]] || continue
    main_exec="$(sed -nE '/^ExecStart=/{s/^ExecStart=//;p;q}' "$main_unit" 2>/dev/null)"
    [[ -n "$main_exec" ]] || continue
    dropin="/etc/systemd/system/${unit}.service.d/99-hometunnel-banner.conf"
    if [[ "$main_exec" == *'-b /etc/issue.net'* ]]; then
      if [[ -f "$dropin" ]]; then
        rm -f "$dropin"
        systemctl daemon-reload
        systemctl restart "$unit" 2>/dev/null || :
      fi
      continue
    fi
    expected="[Service]"$'\n'"ExecStart="$'\n'"ExecStart=${main_exec} -b /etc/issue.net"
    mkdir -p "/etc/systemd/system/${unit}.service.d"
    if [[ "$(cat "$dropin" 2>/dev/null)" != "$expected" ]]; then
      printf '%s\n' "$expected" > "$dropin"
      systemctl daemon-reload
      systemctl restart "$unit" 2>/dev/null || :
    fi
  done < <(systemctl list-unit-files --type=service --no-legend 2>/dev/null \
    | awk '{print $1}' | grep -i 'dropbear' || true)
  local latest
  latest="$(journalctl -u dropbear -u hometunnel-v6-dropbear -u ssh -u hometunnel-v6-ssh-backend -n 200 --no-pager 2>/dev/null \
    | grep -ioE "(password auth succeeded for '|accepted (password|publickey) for )[a-zA-Z0-9_-]+" \
    | sed -E "s/.*for '?([a-zA-Z0-9_-]+)$/\1/" \
    | grep -v -E '^(ubuntu|root)$' | tail -n1)"
  [[ -n "$latest" ]] && update_banner "$latest"
  return 0
}

# --- Daemon generators (installed only on explicit request) ---
write_daemon() {
  local name="$1" desc="$2" body="$3" bash_bin
  local path="$BIN_DIR/ht-${name}.sh" unit="$UNIT_DIR/ht-${name}.service"
  bash_bin="$(command -v bash)"
  local new_script="#!/usr/bin/env bash"$'\n'"$body"
  local new_unit="[Unit]"$'\n'"Description=$desc"$'\n'"After=network.target dropbear.service hometunnel-v6-dropbear.service ssh.service"$'\n\n'"[Service]"$'\n'"Type=simple"$'\n'"ExecStart=$bash_bin $path"$'\n'"Restart=always"$'\n'"RestartSec=3"$'\n\n'"[Install]"$'\n'"WantedBy=multi-user.target"
  if [[ "$(cat "$path" 2>/dev/null)" != "$new_script" ]]; then
    printf '%s\n' "$new_script" > "$path"
    chmod 755 "$path"
    HT_LIMITS_DAEMON_CHANGED=1
  fi
  if [[ "$(cat "$unit" 2>/dev/null)" != "$new_unit" ]]; then
    printf '%s\n' "$new_unit" > "$unit"
    HT_LIMITS_DAEMON_CHANGED=1
  fi
}
install_daemons() {
  [[ $EUID -eq 0 ]] || { echo 'run as root' >&2; return 1; }
  HT_LIMITS_DAEMON_CHANGED=0
  ensure_dbs
  install -m 755 "${BASH_SOURCE[0]}" "$BIN_DIR/ht-user-limits.sh"
  echo '[*] Installing HomeTunnel SSH limit daemons...'
  purge_service_rows
  purge_orphans
  seed_defaults
  configure_banner
  proto_enable_logs
  proto_quota_sync
write_daemon data-tracker 'HomeTunnel SSH Data Limit Tracker' "$(cat <<'DAEMON'
set -uo pipefail
LIMIT_DB=/etc/ssh-limit/user_data_limits.db
IDLE_TTL="${HT_IDLE_TTL:-300}"
tick=0
while true; do
  bash /usr/local/bin/ht-user-limits.sh refresh-sessions </dev/null >/dev/null 2>&1 || :
  if [[ -f "$LIMIT_DB" ]]; then
    while IFS=: read -r u limit_mb used_bytes; do
      [[ -z "$u" || "$u" =~ ^# ]] && continue
      [[ "$u" == "root" || "$u" == "ubuntu" ]] && continue
      limit_mb=${limit_mb:-5120}; used_bytes=${used_bytes:-0}
      if (( used_bytes / 1048576 < limit_mb )); then
        pwst="$(passwd -S "$u" </dev/null 2>/dev/null || true)"; pwst="${pwst#* }"; pwst="${pwst%% *}"
        [[ "$pwst" == "L" ]] && passwd -u "$u" </dev/null >/dev/null 2>&1 || :
      fi
      curr_sum=0
      while IFS= read -r pid; do
        [[ -f "/proc/$pid/io" ]] || continue
        r_char=0; w_char=0
        while IFS= read -r io_line; do
          case "$io_line" in
            rchar:*) r_char="${io_line#rchar:}"; r_char="${r_char// /}" ;;
            wchar:*) w_char="${io_line#wchar:}"; w_char="${w_char// /}" ;;
          esac
        done < "/proc/$pid/io" 2>/dev/null
        curr=$(( ${r_char:-0} + ${w_char:-0} ))
        track="/tmp/.ht_io_${pid}"
        [[ -f "$track" ]] && last=$(cat "$track" 2>/dev/null) || last=0
        last=${last:-0}
        if (( curr > last )); then
          echo "$curr" > "$track"
          date +%s > "/tmp/.ht_seen_${pid}"
          curr_sum=$(( curr_sum + curr - last ))
        else
          seen_file="/tmp/.ht_seen_${pid}"
          if [[ -f "$seen_file" ]]; then
            seen="$(cat "$seen_file" 2>/dev/null || echo 0)"
            now="$(date +%s)"
            if (( seen > 0 && now - seen > IDLE_TTL )); then
              kill -9 "$pid" 2>/dev/null || :
              rm -f "$track" "$seen_file"
              continue
            fi
          else
            date +%s > "$seen_file"
          fi
        fi
      done <<< "$(cat "/tmp/.ht_sessions_$u" 2>/dev/null)"
      if (( curr_sum > 0 )); then
        used_bytes=$(( used_bytes + curr_sum ))
        tmp="$(mktemp "${LIMIT_DB}.XXXXXX")"
        awk -F: -v u="$u" -v l="$limit_mb" -v b="$used_bytes" '$1 == u {print u ":" l ":" b; next} {print}' "$LIMIT_DB" > "$tmp"
        mv -f "$tmp" "$LIMIT_DB"
        used_mb=$(( used_bytes / 1048576 ))
        if (( used_mb >= limit_mb )); then
          while IFS= read -r pid; do kill -9 "$pid" 2>/dev/null || :; done <<< "$(cat "/tmp/.ht_sessions_$u" 2>/dev/null)"
          passwd -l "$u" </dev/null >/dev/null 2>&1 || :
        fi
      fi
    done < "$LIMIT_DB"
  fi
  bash /usr/local/bin/ht-user-limits.sh proto-collect "${curr_sum:-0}" </dev/null >/dev/null 2>&1 || :
  (( ++tick % 30 == 0 )) && {
    for sf in /tmp/.ht_seen_*; do
      [[ -f "$sf" ]] || continue
      p="${sf##*/}"; p="${p#.ht_seen_}"
      [[ -d "/proc/$p" ]] || rm -f "$sf" "/tmp/.ht_io_$p"
    done
  }
  sleep 5
done
DAEMON
)"
  write_daemon device-limiter 'HomeTunnel SSH Device Limiter' "$(cat <<'DAEMON'
set -uo pipefail
LIMIT_DB=/etc/ssh-limit/user_limits.db
while true; do
  if [[ -f "$LIMIT_DB" ]]; then
    while IFS=: read -r user max_dev; do
      [[ -z "$user" || "$user" =~ ^# ]] && continue
      [[ "$user" == "root" || "$user" == "ubuntu" ]] && continue
      max_dev=${max_dev:-1}
      pids=(); while IFS= read -r pid; do pids+=("$pid"); done <<< "$(cat "/tmp/.ht_sessions_$user" 2>/dev/null)"
      count=${#pids[@]}
      if (( count > max_dev )); then
        for (( i=0; i<count-max_dev; i++ )); do kill -9 "${pids[$i]}" 2>/dev/null || :; done
      fi
      bash /usr/local/bin/ht-user-limits.sh proto-devices "$user" "$max_dev" </dev/null >/dev/null 2>&1 || :
    done < "$LIMIT_DB"
  fi
  sleep 6
done
DAEMON
)"
  write_daemon speed-limiter 'HomeTunnel SSH Speed Limiter' "$(cat <<'DAEMON'
set -uo pipefail
SPEED_DB=/etc/ssh-limit/user_speed_limits.db
IFACE="$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -n1)"
[[ -z "$IFACE" ]] && IFACE=ens5
last_rate=""
while true; do
  if [[ -f "$SPEED_DB" && -x "$(command -v tc)" ]]; then
    target=0
    while IFS=: read -r user speed_mbps; do
      [[ -z "$user" || "$user" =~ ^# || "$user" == "root" || "$user" == "ubuntu" ]] && continue
      [[ "$speed_mbps" =~ ^[0-9]+$ ]] && (( speed_mbps > 0 )) || continue
      online="$(bash /usr/local/bin/ht-user-limits.sh online "$user" </dev/null)"
      if (( online > 0 )); then target="$speed_mbps"; break; fi
    done < "$SPEED_DB"
    if (( target > 0 )); then
      rate="$(awk -v s="$target" 'BEGIN {printf "%.0f", s * 760}')"
      burst="$(awk -v s="$target" 'BEGIN {b = s * 10; if (b < 10) b = 10; if (b > 64) b = 64; printf "%.0fk", b}')"
      if [[ "$last_rate" != "$rate" ]]; then
        tc qdisc del dev "$IFACE" root 2>/dev/null || :
        tc qdisc add dev "$IFACE" root handle 1: tbf rate "${rate}kbit" burst "$burst" latency 50ms 2>/dev/null || :
        last_rate="$rate"
      fi
    elif [[ -n "$last_rate" ]]; then
      tc qdisc del dev "$IFACE" root 2>/dev/null || :
      last_rate=""
    fi
  fi
  sleep 5
done
DAEMON
)"
  write_daemon live-banner 'HomeTunnel SSH Live Dynamic Banner' "$(cat <<'DAEMON'
set -uo pipefail
banner_user_file=/tmp/.ht_banner_user
cursor_file=/tmp/.ht_banner_cursor
auth_units=(-u dropbear -u hometunnel-v6-dropbear -u ssh -u hometunnel-v6-ssh-backend)
have=' dropbear hometunnel-v6-dropbear ssh hometunnel-v6-ssh-backend '
while IFS= read -r au; do
  [[ -n "$au" && "$au" != *@* ]] || continue
  [[ "$have" == *" $au "* ]] && continue
  auth_units+=(-u "$au")
done < <(systemctl list-unit-files --type=service --no-legend 2>/dev/null \
  | awk '{print $1}' | grep -i 'dropbear' || true)
last_user="$(awk -F: '$1 != "" && $1 !~ /^(root|ubuntu|hometunnel-)/ {print $1; exit}' /etc/ssh-limit/user_data_limits.db 2>/dev/null || true)"
[[ -n "$last_user" ]] && printf '%s\n' "$last_user" > "$banner_user_file"
last_banner_user=''; last_refresh=0
while true; do
  lines="$(journalctl "${auth_units[@]}" -n 60 --no-pager -o short-iso 2>/dev/null || true)"
  prev="$(cat "$cursor_file" 2>/dev/null || true)"
  if [[ -z "$prev" ]]; then seen=1; else seen=0; fi
  pending=''; newest=''
  while IFS= read -r line; do
    [[ -n "$prev" && "$line" == "$prev" ]] && { seen=1; continue; }
    (( seen )) || continue
    case "${line,,}" in
      *"password auth succeeded for '"*|*"accepted password for "*|*"accepted publickey for "*) ;;
      *) continue ;;
    esac
    u="$(printf '%s' "$line" | grep -ioE "(password auth succeeded for '|accepted (password|publickey) for )[a-zA-Z0-9_-]+" | sed -E "s/.*for '?([a-zA-Z0-9_-]+)$/\1/" | tail -n1)"
    [[ -n "$u" && "$u" != root && "$u" != ubuntu ]] || continue
    pending="$u"; newest="$line"
  done <<< "$lines"
  if [[ -n "$pending" ]]; then
    printf '%s\n' "$pending" > "$banner_user_file"
    printf '%s\n' "$newest" > "$cursor_file.tmp.$$" && mv -f "$cursor_file.tmp.$$" "$cursor_file" || :
    bash /usr/local/bin/ht-user-limits.sh set-banner "$pending" </dev/null >/dev/null 2>&1 || :
    last_banner_user="$pending"; last_refresh="$(date +%s)"
  else
    u="$(cat "$banner_user_file" 2>/dev/null || true)"
    [[ -z "$u" ]] && u="$last_user"
    if [[ -n "$u" ]] && { [[ "$u" != "$last_banner_user" ]] || (( $(date +%s) - last_refresh >= 30 )); }; then
      bash /usr/local/bin/ht-user-limits.sh set-banner "$u" </dev/null >/dev/null 2>&1 || :
      last_banner_user="$u"; last_refresh="$(date +%s)"
    fi
  fi
  sleep 2
done
DAEMON
)"
  printf '#!/usr/bin/env bash\nexec bash /usr/local/bin/ht-user-limits.sh online "$1"\n' > "$BIN_DIR/ht-get-online-users"
  chmod 755 "$BIN_DIR/ht-get-online-users"
  systemctl daemon-reload
  for name in data-tracker device-limiter speed-limiter live-banner; do
    systemctl enable --now "ht-${name}.service" || echo "[!] Could not enable ht-${name}.service"
  done
  # Always restart: a previously written daemon unit/script can still be running
  # an older in-memory version even when its files on disk are unchanged.
  for name in data-tracker device-limiter speed-limiter live-banner; do
    systemctl restart "ht-${name}.service" || echo "[!] Could not restart ht-${name}.service"
  done
  for name in data-tracker device-limiter speed-limiter live-banner; do
    systemctl is-active --quiet "ht-${name}.service" || echo "[!] ht-${name}.service is not running"
  done
  echo '[+] Limit daemons installed.'
}

# --- Interactive menus ---
pause_() { echo; read -r -p 'Press Enter to continue... ' _ || :; }
read_int() {
  local prompt="$1" var="$2" min="$3" max="$4" val
  while true; do
    read -r -p "$prompt" val || return 1
    [[ "$val" =~ ^[0-9]+$ ]] && (( val >= min && val <= max )) || { echo "Enter a number between $min and $max."; continue; }
    printf -v "$var" '%s' "$val"
    return 0
  done
}
pick_user() {
  local users=() i u
  local raw_users; raw_users="$(list_all_users)"
  users=()
  [[ -n "$raw_users" ]] && while IFS= read -r u; do users+=("$u"); done <<< "$raw_users"
  if (( ${#users[@]} == 0 )); then echo 'No VPN users found.'; pause_; return 1; fi
  echo
  for i in "${!users[@]}"; do printf '  [%d] %s\n' "$((i+1))" "${users[$i]}"; done
  echo '  [0] Back'
  read_int '  ► Select user: ' idx 0 "${#users[@]}" || return 1
  [[ "$idx" == 0 ]] && return 1
  selected_user="${users[$((idx-1))]}"
}
sync_store_limits() {
  local u="$1" store="/etc/hometunnel-v6/ssh-users.json" tmp dl q_mb sp
  dl="$(db_field "$u" 2 "$LIMIT_DB")"; [[ "$dl" =~ ^[0-9]+$ ]] || dl=1
  q_mb="$(db_field "$u" 2 "$DATA_DB")"; [[ "$q_mb" =~ ^[0-9]+$ ]] || q_mb=5120
  sp="$(db_field "$u" 2 "$SPEED_DB")"; [[ "$sp" =~ ^[0-9]+$ ]] || sp=0
  [[ -s "$store" ]] && command -v jq >/dev/null 2>&1 || return 0
  tmp="$(mktemp "${store}.XXXXXX")" || return 0
  if jq --arg name "$u" --arg dev "$dl" --arg gb "$(awk -v v="$q_mb" 'BEGIN {printf "%.2f", v/1024}')" --arg speed "$sp" \
    'map(if .name == $name then .deviceLimit = $dev | .quotaGb = $gb | .speedMbps = $speed else . end)' \
    "$store" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$store"
  else
    rm -f "$tmp"
  fi
}
manage_user_limits() {
  local u="$1" act nd nq ns new_mb cur_q cur_used
  while true; do
    clear
    cur_q="$(db_field "$u" 2 "$DATA_DB")"; [[ "$cur_q" =~ ^[0-9]+$ ]] || cur_q=5120
    cur_used="$(db_field "$u" 3 "$DATA_DB")"; [[ "$cur_used" =~ ^[0-9]+$ ]] || cur_used=0
    echo "${CYAN}=====================================================${PLAIN}"
    echo "          ${YELLOW}EDIT LIMITS FOR USER: ${GREEN}$u${PLAIN}"
    echo "${CYAN}=====================================================${PLAIN}"
    local dl; dl="$(db_field "$u" 2 "$LIMIT_DB")"; [[ "$dl" =~ ^[0-9]+$ ]] || dl=1
    printf '  %-20s : %s Device(s)\n' 'Device Limit' "$dl"
    printf '  %-20s : %.2f GB\n' 'Total Data Quota' "$(awk -v v="$cur_q" 'BEGIN {printf "%.2f", v/1024}')"
    printf '  %-20s : %.1f MB\n' 'Data Used' "$(awk -v v="$cur_used" 'BEGIN {printf "%.1f", v/1048576}')"
    printf '  %-20s : %s\n' 'Speed Limit' "$(speed_text "$u")"
    printf '  %-20s : %s\n' 'Account Expiry' "$(expire_date "$u")"
    echo "${CYAN}-----------------------------------------------------${PLAIN}"
    echo '  [1] Edit device limit'
    echo '  [2] Edit data quota (GB)'
    echo '  [3] Edit speed limit (Mbps, 0 = unlimited)'
    echo '  [4] Reset used data to 0 MB'
    echo '  [5] Change expiry (days, 0 = lifetime)'
    echo '  [0] Back'
    echo "${CYAN}=====================================================${PLAIN}"
    read -r -p '  ► Select action: ' act
    case "$act" in
      1) read_int '  New device limit: ' nd 1 100 && db_put "$LIMIT_DB" "$u" "$u:$nd" \
           && sync_store_limits "$u" && update_banner "$u" && echo 'Device limit updated.' ;;
      2) read -r -p '  New quota in GB (e.g. 10 or 0.1): ' nq
          if [[ "$nq" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            new_mb="$(awk -v q="$nq" 'BEGIN {printf "%.0f", q * 1024}')"
            (( new_mb < 1 )) && new_mb=1
            db_put "$DATA_DB" "$u" "$u:$new_mb:$cur_used" \
              && sync_store_limits "$u" && update_banner "$u" && echo "Data quota updated to ${nq} GB."
          else echo 'Invalid quota.'; fi ;;
      3) read_int '  New speed in Mbps (0 = unlimited): ' ns 0 100000 && db_put "$SPEED_DB" "$u" "$u:$ns" \
           && sync_store_limits "$u" && update_banner "$u" && echo 'Speed limit updated.' ;;
       4) reset_user_data "$u" ;;
      5) read_int '  New expiry in days (0 = lifetime): ' nd 0 36500
         if (( nd == 0 )); then chage -E -1 "$u" 2>/dev/null && echo 'Expiry set to lifetime.'
         else chage -E "$(date -d "+${nd} days" +%Y-%m-%d)" "$u" 2>/dev/null && echo "Expiry set to +${nd} days."; fi ;;
      0) return ;;
      *) echo 'Invalid option.' ;;
    esac
    pause_
  done
}
limits_status_menu() {
  while true; do
    clear
    echo "${CYAN}==================================================================================${PLAIN}"
    echo "        ${YELLOW}SELECT VPN USER TO MANAGE LIMITS (ALL PROTOCOLS)${PLAIN}"
    echo "${CYAN}==================================================================================${PLAIN}"
    local users=() i u d_lim q_lim u_used u_used_mb q_gb s_lim online st
    local raw_users; raw_users="$(list_all_users)"
  users=()
  [[ -n "$raw_users" ]] && while IFS= read -r u; do users+=("$u"); done <<< "$raw_users"
    (( ${#users[@]} )) || { echo 'No VPN users found.'; pause_; return; }
    printf '  %-5s %-15s %-10s %-14s %-11s %-11s %-8s\n' 'NO' 'USERNAME' 'DEVICE' 'USED DATA' 'QUOTA' 'SPEED' 'ONLINE'
    echo "${CYAN}----------------------------------------------------------------------------------${PLAIN}"
    for i in "${!users[@]}"; do
      u="${users[$i]}"
      d_lim="$(db_field "$u" 2 "$LIMIT_DB")"; [[ "$d_lim" =~ ^[0-9]+$ ]] || d_lim=1
      q_lim="$(db_field "$u" 2 "$DATA_DB")"; [[ "$q_lim" =~ ^[0-9]+$ ]] || q_lim=5120
      u_used="$(db_field "$u" 3 "$DATA_DB")"; [[ "$u_used" =~ ^[0-9]+$ ]] || u_used=0
      u_used_mb="$(awk -v v="$u_used" 'BEGIN {printf "%.1f MB", v/1048576}')"
      q_gb="$(awk -v v="$q_lim" 'BEGIN {printf "%.2f GB", v/1024}')"
      s_lim="$(speed_text "$u")"
      online="$(proto_online_total "$u")"
      printf '  [%d]   %-15s %-10s %-14s %-11s %-11s %s/%s\n' "$((i+1))" "$u" "$d_lim Dev" "$u_used_mb" "$q_gb" "$s_lim" "$online" "$d_lim"
    done
    echo '  [0] Back'
    echo "${CYAN}==================================================================================${PLAIN}"
    read -r -p '  ► Select user: ' u_idx || return
    [[ "$u_idx" == 0 ]] && return
    if [[ "$u_idx" =~ ^[0-9]+$ ]] && (( u_idx >= 1 && u_idx <= ${#users[@]} )); then
      manage_user_limits "${users[$((u_idx-1))]}"
    fi
  done
}
users_full_status() {
  clear
  echo "${CYAN}========================================================================================${PLAIN}"
  echo "          ${YELLOW}VPN USERS FULL STATUS (ALL PROTOCOLS)${PLAIN}"
  echo "${CYAN}========================================================================================${PLAIN}"
  printf '  %-13s %-12s %-13s %-11s %-11s %-11s %-14s\n' 'USERNAME' 'ONLINE/LIMIT' 'USED DATA' 'QUOTA' 'REMAINING' 'SPEED' 'EXPIRED'
  echo "${CYAN}----------------------------------------------------------------------------------------${PLAIN}"
  local u dev_limit speed_limit online_count_ used_mb rem_gb quota_gb exp_date q_lim used
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    dev_limit="$(db_field "$u" 2 "$LIMIT_DB")"; [[ "$dev_limit" =~ ^[0-9]+$ ]] || dev_limit=1
    speed_limit="$(speed_text "$u")"
    q_lim="$(db_field "$u" 2 "$DATA_DB")"; [[ "$q_lim" =~ ^[0-9]+$ ]] || q_lim=5120
    used="$(db_field "$u" 3 "$DATA_DB")"; [[ "$used" =~ ^[0-9]+$ ]] || used=0
    online_count_="$(proto_online_total "$u")"
    used_mb="$(awk -v v="$used" 'BEGIN {printf "%.1f MB", v/1048576}')"
    rem_gb="$(awk -v l="$q_lim" -v b="$used" 'BEGIN {r=(l-b/1048576)/1024; if (r<0) r=0; printf "%.2f GB", r}')"
    quota_gb="$(awk -v v="$q_lim" 'BEGIN {printf "%.2f GB", v/1024}')"
    exp_date="$(expire_date "$u")"
    printf '  %-13s %-12s %-13s %-11s %-11s %-11s %-14s\n' "$u" "$online_count_/$dev_limit" "$used_mb" "$quota_gb" "$rem_gb" "$speed_limit" "$exp_date"
  done <<< "$(list_all_users)"
  echo "${CYAN}========================================================================================${PLAIN}"
  pause_
}
user_manager_menu() {
  while true; do
    clear
    echo "${YELLOW}=== USER MANAGER ===${PLAIN}"
    echo '  [1] Add new VPN user'
    echo '  [2] Delete VPN user'
    echo '  [3] Renew / reset user quota'
    echo '  [4] Change user expiry date'
    echo '  [0] Back'
    echo "${CYAN}----------------------------------------${PLAIN}"
    read -r -p '  ► Select option: ' uopt
    local u p dl qg sl exp_days sel_user new_days q_mb nq
    case "$uopt" in
      1)
        read -r -p '  Username: ' u
        if ! valid_user "$u"; then echo 'Invalid username.'; pause_; continue; fi
        read -r -p '  Password: ' p
        read -r -p '  Device limit (e.g. 1): ' dl; [[ "$dl" =~ ^[0-9]+$ ]] || dl=1
        read -r -p '  Quota in GB (e.g. 5 or 0.1): ' qg; [[ "$qg" =~ ^[0-9]+([.][0-9]+)?$ ]] || qg=5
        read -r -p '  Speed limit in Mbps (0 = unlimited): ' sl; [[ "$sl" =~ ^[0-9]+$ ]] || sl=0
        read -r -p '  Expiry in days (0 = lifetime): ' exp_days; [[ "$exp_days" =~ ^[0-9]+$ ]] || exp_days=30
        if id -u "$u" >/dev/null 2>&1; then echo "User '$u' already exists."; pause_; continue; fi
        useradd -m -s /bin/bash "$u" || { echo 'useradd failed.'; pause_; continue; }
        echo "$u:$p" | chpasswd
        (( exp_days > 0 )) && chage -E "$(date -d "+${exp_days} days" +%Y-%m-%d)" "$u" 2>/dev/null || :
        q_mb="$(awk -v q="$qg" 'BEGIN {printf "%.0f", q * 1024}')"; (( q_mb < 1 )) && q_mb=100
        db_put "$LIMIT_DB" "$u" "$u:$dl"
        db_put "$DATA_DB" "$u" "$u:$q_mb:0"
        db_put "$SPEED_DB" "$u" "$u:$sl"
        passwd -u "$u" >/dev/null 2>&1 || :
        proto_quota_sync
        echo -e "${GREEN}User '$u' created with ${qg} GB quota.${PLAIN}"
        create_all_protocols "$u" "$exp_days"
        pause_ ;;
      2)
        pick_user || continue
        u="$selected_user"
        read -r -p "  Delete '$u' and all its sessions? [y/N] " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
          remove_all_protocols "$u"
          passwd -l "$u" </dev/null >/dev/null 2>&1 || :
          pkill -9 -u "$u" 2>/dev/null || :
          userdel -f -r "$u" 2>/dev/null || :
          db_del "$LIMIT_DB" "$u"
          db_del "$DATA_DB" "$u"
          db_del "$SPEED_DB" "$u"
          proto_quota_sync
          echo -e "${GREEN}User '$u' removed.${PLAIN}"
        fi
        pause_ ;;
      3)
        read -r -p '  Username to renew quota: ' u
        read -r -p '  New quota in GB (e.g. 5 or 0.1): ' nq
        if [[ "$nq" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
          new_mb="$(awk -v q="$nq" 'BEGIN {printf "%.0f", q * 1024}')"; (( new_mb < 1 )) && new_mb=100
          db_put "$DATA_DB" "$u" "$u:$new_mb:0"
          passwd -u "$u" >/dev/null 2>&1 || :
          sync_store_limits "$u"
          proto_quota_sync
          update_banner "$u"
          echo -e "${GREEN}Quota renewed for '$u' to ${nq} GB.${PLAIN}"
        fi
        pause_ ;;
      4)
        pick_user || continue
        sel_user="$selected_user"
        read_int '  New expiry in days from today (0 = lifetime): ' new_days 0 36500 || continue
        if (( new_days == 0 )); then chage -E -1 "$sel_user" 2>/dev/null && echo 'Set to lifetime.'
        else chage -E "$(date -d "+${new_days} days" +%Y-%m-%d)" "$sel_user" 2>/dev/null && echo "Expiry updated to +${new_days} days."; fi
        pause_ ;;
      0) return ;;
      *) echo 'Invalid option.' ;;
    esac
  done
}

reset_user_data() {
  local u="$1" cur_q
  valid_user "$u" || return 1
  cur_q="$(db_field "$u" 2 "$DATA_DB")"; [[ "$cur_q" =~ ^[0-9]+$ ]] || cur_q=5120
  db_put "$DATA_DB" "$u" "$u:$cur_q:0"
  passwd -u "$u" >/dev/null 2>&1 || :
  proto_quota_sync
  update_banner "$u"
  echo "Used data reset to 0 MB for '$u'."
}

set_user_limits() {
  local u="$1" dev="${2:-1}" gb="${3:-5}" speed="${4:-0}" mb cur_used
  valid_user "$u" || return 1
  [[ "$dev" =~ ^[0-9]+$ ]] || dev=1
  [[ "$gb" =~ ^[0-9]+([.][0-9]+)?$ ]] || gb=5
  [[ "$speed" =~ ^[0-9]+$ ]] || speed=0
  mb="$(awk -v q="$gb" 'BEGIN {printf "%.0f", q * 1024}')"; (( mb < 1 )) && mb=1
  cur_used="$(db_field "$u" 3 "$DATA_DB")"; [[ "$cur_used" =~ ^[0-9]+$ ]] || cur_used=0
  db_put "$LIMIT_DB" "$u" "$u:$dev"
  db_put "$DATA_DB" "$u" "$u:$mb:$cur_used"
  db_put "$SPEED_DB" "$u" "$u:$speed"
  (( cur_used / 1048576 < mb )) && passwd -u "$u" >/dev/null 2>&1 || :
  sync_store_limits "$u"
  update_banner "$u"
  proto_quota_sync
}
remove_user_records() {
  local u="$1"
  db_del "$LIMIT_DB" "$u"
  db_del "$DATA_DB" "$u"
  db_del "$SPEED_DB" "$u"
  proto_lock_remove "$u"
  proto_quota_sync
}
purge_service_rows() {
  local db u
  ensure_dbs
  for db in "$LIMIT_DB" "$DATA_DB" "$SPEED_DB"; do
    while IFS=: read -r u _; do
      [[ $u == hometunnel-* ]] && db_del "$db" "$u"
    done < "$db"
  done
}

case "${1:-limits}" in
  version) echo 'HomeTunnel user-limits v53 (tls-auth auth SHA1 app compatibility)' ;;
  install) install_daemons ;;
  limits|menu) limits_status_menu ;;
  status) users_full_status ;;
  users) user_manager_menu ;;
  seed) seed_defaults ;;
  configure-banner) configure_banner ;;
  set-limits) set_user_limits "${2:-}" "${3:-}" "${4:-}" "${5:-}" ;;
  remove-user) remove_user_records "${2:-}" ;;
  clean-service-rows) purge_service_rows ;;
  online) online_count "${2:-}" ;;
  session-pids) session_pids "${2:-}" ;;
  refresh-sessions) refresh_sessions ;;
  sync) proto_sync_user "${2:-}" ;;
  create-all) create_all_protocols "${2:-}" "${3:-30}" ;;
  show-all) proto_show_all "${2:-}" ;;
  show-all-menu) proto_show_all_menu ;;
  purge-orphans) purge_orphans ;;
  set-cred)
    if valid_user "${2:-}" && [[ "${3:-}" == openvpn || "${3:-}" == hysteria1 ]] && [[ -n "${4:-}" ]]; then
      proto_cred_set "$PROTO_STATE_DIR" "$2" "$3" "$4" && echo "Saved $3 credential for $2."
    else
      echo 'Usage: set-cred USER {openvpn|hysteria1} PASS' >&2; exit 1
    fi ;;
  remove-all) remove_all_protocols "${2:-}" ;;
  proto-collect) proto_collect "${2:-0}" ;;
  proto-status) proto_status "${2:-}" ;;
  proto-locks) { [[ -f "$LOCK_DB" ]] && cat "$LOCK_DB"; } || : ;;
  proto-devices) proto_device_enforce "${2:-}" "${3:-1}" ;;
  proto-online) proto_online_total "${2:-}" ;;
  set-banner) update_banner "${2:-}" ;;
  reset-data) reset_user_data "${2:-}" ;;
  banner) cat /etc/issue.net 2>/dev/null || echo 'No banner file found.' ;;
  diag)
    echo "LIMIT_DB=$LIMIT_DB"; cat "$LIMIT_DB" 2>/dev/null || :
    echo "DATA_DB=$DATA_DB"; cat "$DATA_DB" 2>/dev/null || :
    echo "SPEED_DB=$SPEED_DB"; cat "$SPEED_DB" 2>/dev/null || :
    echo 'HELPER CHECKSUMS:'; sha256sum "$0" /usr/local/bin/ht-user-limits.sh 2>/dev/null || :
    echo 'DAEMONS:'
    for n in data-tracker device-limiter speed-limiter live-banner; do
      unit="ht-${n}.service"
      active="$(systemctl is-active "$unit" 2>/dev/null || echo inactive)"
      enabled="$(systemctl is-enabled "$unit" 2>/dev/null || echo disabled)"
      pid="$(systemctl show "$unit" -p MainPID --value 2>/dev/null || echo 0)"
      [[ -f "$UNIT_DIR/$unit" ]] || enabled='no-unit-file'
      printf '  %-16s active=%-10s enabled=%-10s pid=%s\n' "$n" "$active" "$enabled" "$pid"
    done
    echo 'SESSIONS:'
    while IFS=: read -r u _; do
      [[ -n "$u" ]] || continue
      printf '  %-16s ssh=%s total=%s pids=%s\n' "$u" "$(online_count "$u")" "$(proto_online_total "$u")" "$(session_pids "$u" | paste -sd, -)"
    done < "$DATA_DB"
    echo 'PROTOCOLS:'
    while IFS=: read -r u _; do
      [[ -n "$u" ]] || continue
      printf '  USER %s\n' "$u"
      proto_status "$u"
    done < "$DATA_DB"
    echo 'SSH-LIKE PROCESSES:'
    for path in /proc/[0-9]*; do
      comm="$(cat "$path/comm" 2>/dev/null)"
      [[ $comm == dropbear || $comm == sshd || $comm == bash || $comm == sh ]] || continue
      owner="$(proc_uid "$path")"
      stat_fields "$path" || continue
      printf '  pid=%-7s ppid=%-7s uid=%-6s comm=%-12s state=%s\n' "${path##*/}" "$STAT_PPID" "$owner" "$comm" "$STAT_STATE"
    done
    echo 'RECENT AUTH:'
    journal_units
    journalctl "${JOURNAL_UNITS[@]}" -n 2000 --no-pager -o short-iso 2>/dev/null \
      | grep -iE "password auth succeeded for|accepted (password|publickey) for" | tail -n 10 || :
    echo 'BANNER:'
    grep -E 'Used Data|Remaining Data|Device Limit|Speed Limit' /etc/issue.net 2>/dev/null \
      | sed -E 's/<[^>]*>//g' | head -n 4 || :
    echo 'BANNER LISTENERS:'
    while IFS= read -r u; do
      [[ -n "$u" && "$u" != *@* ]] || continue
      e="$(systemctl show -p ExecStart --value "$u" 2>/dev/null || echo '-')"
      [[ "$e" == *'-b /etc/issue.net'* ]] && b=yes || b=NO
      printf '  %-32s port-banner=%-3s exec=%s\n' "$u" "$b" "$e"
    done < <(systemctl list-unit-files --type=service --no-legend 2>/dev/null \
      | awk '{print $1}' | grep -i 'dropbear' || true)
    printf '  %-32s %s\n' 'ssh (22)' \
      "$(grep -hE '^[[:space:]]*Banner[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | tail -n1 || echo NO)"
    printf '  %-32s %s\n' 'ssh-backend (2222)' \
      "$(grep -hE '^[[:space:]]*Banner[[:space:]]' /etc/hometunnel-v6/sshd-backend.conf 2>/dev/null | tail -n1 || echo NO)" ;;
  app-profile) proto_ensure_app_profile "${2:-}" && { echo "/etc/openvpn/clients/$2-app.ovpn"; echo "TLS key SHA256: $(proto_tls_crypt_hash)"; } || { echo 'No valid app profile (FastDNS cert and matching tls-auth key required).' >&2; exit 1; } ;;
  tls-auth-migrate) proto_migrate_tls_auth ;;
  *) echo "Usage: $0 {version|install|limits|status|users|seed|clean-service-rows|purge-orphans|configure-banner|set-limits USER DEV GB SPEED|remove-user USER|sync USER|create-all USER DAYS|show-all USER|show-all-menu|set-cred USER PROTO PASS|remove-all USER|online USER|session-pids USER|refresh-sessions|proto-collect DELTA|proto-status USER|proto-locks|proto-devices USER MAX|proto-online USER|set-banner USER|reset-data USER|app-profile USER|tls-auth-migrate|banner|diag}" >&2; exit 1 ;;
esac
