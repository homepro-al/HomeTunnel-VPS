#!/usr/bin/env bash
set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
  C=$'\033[1;36m'; G=$'\033[1;32m'; Y=$'\033[1;33m'; R=$'\033[1;31m'; W=$'\033[1;37m'; B=$'\033[1m'; N=$'\033[0m'
else C= G= Y= R= W= B= N=; fi

line() { printf '%b══════════════════════════════════════════════════════════════════════%b\n' "$C" "$N"; }
pause() { echo; read -r -p 'Press Enter to continue... ' _; }
status() {
  if [[ -s "$state_dir/udpx.json" ]] && systemctl is-active --quiet hometunnel-udpx.service 2>/dev/null; then
    printf '%bINSTALLED & ACTIVE%b' "$G" "$N"
  elif [[ -s "$state_dir/udpx.json" ]]; then printf '%bINSTALLED, INACTIVE%b' "$Y" "$N"
  else printf '%bNOT INSTALLED%b' "$R" "$N"; fi
}
run_action() {
  local label="$1"; shift
  echo; printf '%b%s%b\n' "$B" "$label" "$N"
  if "$@"; then printf '\n%bOperation completed.%b\n' "$G" "$N"; else printf '\n%bOperation failed. Check the previous message.%b\n' "$R" "$N"; fi
  pause
}

while true; do
  clear 2>/dev/null || true
  line
  printf '                 %bUDPX · INSTALLATION MANAGER%b\n' "$B" "$W"
  printf '                 Status: '; status; echo
  line
  printf '  %b[01]%b Install or update UDPX\n' "$Y" "$N"
  printf '  %b[02]%b Audit installation and port 1707\n' "$Y" "$N"
  printf '  %b[03]%b Show details for the Gen app\n' "$Y" "$N"
  printf '  %b[04]%b Desinstalar UDPX\n' "$Y" "$N"
  printf '  %b[00]%b Exit\n' "$Y" "$N"
  line
  read -r -p '  Choose an option: ' choice || exit 0
  case "$choice" in
    1|01) run_action 'Installing or updating UDPX…' bash "$script_dir/udpx-manage.sh" install ;;
    2|02) run_action 'Checking service, key, backend and port…' bash "$script_dir/udpx-1707.sh" audit ;;
    3|03) run_action 'Public details for Gen:' bash "$script_dir/udpx-manage.sh" details ;;
    4|04)
      read -r -p 'Uninstall UDPX? The key will be kept; if there is a 1707 reservation, revert it first. [y/N] ' confirm
      if [[ "$confirm" == [sS] || "$confirm" == [sS][iI] ]]; then run_action 'Desinstalando UDPX…' bash "$script_dir/udpx-manage.sh" uninstall; fi ;;
    0|00) exit 0 ;;
    *) printf '\n%bInvalid option.%b\n' "$R" "$N"; sleep 1 ;;
  esac
done
