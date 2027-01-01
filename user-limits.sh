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
  local uid
  uid="$(id -u "$1" 2>/dev/null || echo 0)"
  [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 && uid != 65534 ))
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

# Active SSH session PIDs for a user, supporting both Dropbear and OpenSSH.
session_pids() {
  local user="$1" pid pids=() seen=() found=0
  if command -v journalctl >/dev/null 2>&1; then
    while IFS= read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      [[ -d "/proc/$pid" ]] || continue
      pids+=("$pid"); found=1
    done <<< "$(journalctl -u dropbear -n 500 --no-pager 2>/dev/null \
      | grep -iE "password auth succeeded for '$user'" \
      | grep -oE 'dropbear\[[0-9]+\]' | tr -d 'dropbear[]' | sort -u)"
  fi
  if command -v ps >/dev/null 2>&1; then
    while IFS=' ' read -r pid owner cmd; do
      [[ "$pid" =~ ^[0-9]+$ && "$owner" == "$user" ]] || continue
      [[ "$cmd" == *sshd:* ]] || continue
      pids+=("$pid"); found=1
    done <<< "$(ps -eo pid=,user=,args= 2>/dev/null)"
  fi
  (( found )) || return 0
  for pid in "${pids[@]}"; do
    local dup=0 s
    for s in "${seen[@]:-}"; do [[ "$s" == "$pid" ]] && dup=1; done
    (( dup )) || seen+=("$pid")
  done
  printf '%s\n' "${seen[@]}"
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
  cat > /etc/issue.net << BANNER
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
  chmod 644 /etc/issue.net
}

# --- Daemon generators (installed only on explicit request) ---
write_daemon() {
  local name="$1" desc="$2" body="$3" path="$BIN_DIR/ht-${name}.sh" unit="$UNIT_DIR/ht-${name}.service" bash_bin
  bash_bin="$(command -v bash)"
  printf '#!/usr/bin/env bash\n%s\n' "$body" > "$path"
  chmod 755 "$path"
  cat > "$unit" << UNIT
[Unit]
Description=$desc
After=network.target dropbear.service ssh.service

[Service]
Type=simple
ExecStart=$bash_bin $path
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
}
install_daemons() {
  [[ $EUID -eq 0 ]] || { echo 'run as root' >&2; return 1; }
  ensure_dbs
  install -m 755 "${BASH_SOURCE[0]}" "$BIN_DIR/ht-user-limits.sh"
  echo '[*] Installing HomeTunnel SSH limit daemons...'
  write_daemon data-tracker 'HomeTunnel SSH Data Limit Tracker' "$(cat <<'DAEMON'
set -uo pipefail
LIMIT_DB=/etc/ssh-limit/user_data_limits.db
while true; do
  if [[ -f "$LIMIT_DB" ]]; then
    while IFS=: read -r u limit_mb used_bytes; do
      [[ -z "$u" || "$u" =~ ^# ]] && continue
      [[ "$u" == "root" || "$u" == "ubuntu" ]] && continue
      limit_mb=${limit_mb:-5120}; used_bytes=${used_bytes:-0}
      if (( used_bytes / 1048576 < limit_mb )); then
        [[ "$(passwd -S "$u" 2>/dev/null | awk '{print $2}')" == "L" ]] && passwd -u "$u" >/dev/null 2>&1 || :
      fi
      curr_sum=0
      while IFS= read -r pid; do
        [[ -f "/proc/$pid/io" ]] || continue
        r_char=$(awk '/^rchar:/ {print $2}' "/proc/$pid/io" 2>/dev/null)
        w_char=$(awk '/^wchar:/ {print $2}' "/proc/$pid/io" 2>/dev/null)
        curr=$(( ${r_char:-0} + ${w_char:-0} ))
        track="/tmp/.ht_io_${pid}"
        [[ -f "$track" ]] && last=$(cat "$track" 2>/dev/null) || last=0
        last=${last:-0}
        if (( curr > last )); then
          echo "$curr" > "$track"
          curr_sum=$(( curr_sum + curr - last ))
        fi
      done <<< "$(bash /usr/local/bin/ht-user-limits.sh session-pids "$u")"
      if (( curr_sum > 0 )); then
        used_bytes=$(( used_bytes + curr_sum ))
        tmp="$(mktemp "${LIMIT_DB}.XXXXXX")"
        awk -F: -v u="$u" -v l="$limit_mb" -v b="$used_bytes" '$1 == u {print u ":" l ":" b; next} {print}' "$LIMIT_DB" > "$tmp"
        mv -f "$tmp" "$LIMIT_DB"
        used_mb=$(( used_bytes / 1048576 ))
        if (( used_mb >= limit_mb )); then
          while IFS= read -r pid; do kill -9 "$pid" 2>/dev/null || :; done <<< "$(bash /usr/local/bin/ht-user-limits.sh session-pids "$u")"
          passwd -l "$u" >/dev/null 2>&1 || :
        fi
      fi
    done < "$LIMIT_DB"
  fi
  sleep 2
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
      pids=(); while IFS= read -r pid; do pids+=("$pid"); done <<< "$(bash /usr/local/bin/ht-user-limits.sh session-pids "$user")"
      count=${#pids[@]}
      if (( count > max_dev )); then
        for (( i=max_dev; i<count; i++ )); do kill -9 "${pids[$i]}" 2>/dev/null || :; done
      fi
    done < "$LIMIT_DB"
  fi
  sleep 2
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
      online="$(bash /usr/local/bin/ht-user-limits.sh online "$user")"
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
  sleep 3
done
DAEMON
)"
  write_daemon live-banner 'HomeTunnel Dropbear Live Dynamic Banner' "$(cat <<'DAEMON'
set -uo pipefail
LIMIT_DB=/etc/ssh-limit/user_limits.db
last_user=""
if [[ -x /usr/local/bin/ht-user-limits.sh ]]; then
  for svc in dropbear ssh; do
    u="$(journalctl -u "$svc" -n 30 --no-pager 2>/dev/null | grep -oE "(password auth succeeded for '|Accepted password for )[a-zA-Z0-9_-]+" | awk -F"'" '{print $2}' | grep -v -E '^(ubuntu|root)$' | tail -n1)"
    [[ -n "$u" ]] && last_user="$u" && break
  done
fi
[[ -n "$last_user" ]] && bash /usr/local/bin/ht-user-limits.sh set-banner "$last_user"
for svc in dropbear ssh; do
  stdbuf -oL journalctl -u "$svc" -f -n 0 2>/dev/null | while IFS= read -r line; do
    if echo "$line" | grep -qE "(password auth succeeded|Accepted password)"; then
      user_name="$(echo "$line" | grep -oE "'[a-zA-Z0-9_-]+'" | tr -d "'" | grep -v -E '^(ubuntu|root)$' | head -n1)"
      [[ -n "$user_name" ]] && bash /usr/local/bin/ht-user-limits.sh set-banner "$user_name"
    fi
  done &
done
wait
DAEMON
)"
  printf '#!/usr/bin/env bash\nexec bash /usr/local/bin/ht-user-limits.sh online "$1"\n' > "$BIN_DIR/ht-get-online-users"
  chmod 755 "$BIN_DIR/ht-get-online-users"
  systemctl daemon-reload
  for name in data-tracker device-limiter speed-limiter live-banner; do
    systemctl enable --now "ht-${name}.service" 2>/dev/null || echo "[!] Could not enable ht-${name}.service"
  done
  echo '[+] Limit daemons installed and started.'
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
      1) read_int '  New device limit: ' nd 1 100 && db_put "$LIMIT_DB" "$u" "$u:$nd" && echo 'Device limit updated.' ;;
      2) read -r -p '  New quota in GB (e.g. 10 or 0.1): ' nq
         if [[ "$nq" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
           new_mb="$(awk -v q="$nq" 'BEGIN {printf "%.0f", q * 1024}')"
           (( new_mb < 1 )) && new_mb=1
           db_put "$DATA_DB" "$u" "$u:$new_mb:$cur_used" && echo "Data quota updated to ${nq} GB."
         else echo 'Invalid quota.'; fi ;;
      3) read_int '  New speed in Mbps (0 = unlimited): ' ns 0 100000 && db_put "$SPEED_DB" "$u" "$u:$ns" && echo 'Speed limit updated.' ;;
      4) db_put "$DATA_DB" "$u" "$u:$cur_q:0" && passwd -u "$u" >/dev/null 2>&1 || :; echo 'Used data reset to 0 MB.' ;;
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
    echo "              ${YELLOW}SELECT VPN USER TO MANAGE LIMITS${PLAIN}"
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
      online="$(online_count "$u")"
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
  echo "                    ${YELLOW}VPN USERS FULL STATUS${PLAIN}"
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
    online_count_="$(online_count "$u")"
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
        echo -e "${GREEN}User '$u' created with ${qg} GB quota.${PLAIN}"; pause_ ;;
      2)
        pick_user || continue
        u="$selected_user"
        read -r -p "  Delete '$u' and all its sessions? [y/N] " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
          passwd -l "$u" >/dev/null 2>&1 || :
          pkill -9 -u "$u" 2>/dev/null || :
          userdel -f -r "$u" 2>/dev/null || :
          db_put "$LIMIT_DB" "$u" ''
          db_put "$DATA_DB" "$u" ''
          db_put "$SPEED_DB" "$u" ''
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

limits_menu() {
  local p
  while true; do
    clear
    echo "${RED}=====================================================${PLAIN}"
    echo "      ${YELLOW}★ SSH USER LIMITS (DEV / DATA / SPEED) ★${PLAIN}"
    echo "${RED}=====================================================${PLAIN}"
    echo '  [1] Manage user limits (device / data / speed / expiry)'
    echo '  [2] VPN users full status'
    echo '  [3] User manager (add / delete / renew / expiry)'
    echo '  [4] Install / refresh limit daemons (live banner / tracker)'
    echo '  [5] Show SSH banner (/etc/issue.net)'
    echo '  [0] Back'
    echo "${RED}=====================================================${PLAIN}"
    read -r -p '  ► Select option [0-5]: ' p || return
    case "$p" in
      1) limits_status_menu ;;
      2) users_full_status ;;
      3) user_manager_menu ;;
      4) install_daemons; pause_ ;;
      5) clear; echo "${YELLOW}=== SSH BANNER (/etc/issue.net) ===${PLAIN}"; cat /etc/issue.net 2>/dev/null || echo 'No banner file found.'; pause_ ;;
      0) return ;;
      *) sleep 1 ;;
    esac
  done
}

case "${1:-menu}" in
  menu) limits_menu ;;
  install) install_daemons ;;
  limits) limits_status_menu ;;
  status) users_full_status ;;
  users) user_manager_menu ;;
  online) online_count "${2:-}" ;;
  session-pids) session_pids "${2:-}" ;;
  set-banner) update_banner "${2:-}" ;;
  banner) cat /etc/issue.net 2>/dev/null || echo 'No banner file found.' ;;
  *) echo "Usage: $0 {menu|install|limits|status|users|online USER|set-banner USER|banner}" >&2; exit 1 ;;
esac
