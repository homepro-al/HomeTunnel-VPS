#!/usr/bin/env bash
set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
  C=$'\033[1;36m'; G=$'\033[1;32m'; Y=$'\033[1;33m'; R=$'\033[1;31m'; W=$'\033[1;37m'; B=$'\033[1m'; N=$'\033[0m'
else C= G= Y= R= W= B= N=; fi

line() { printf '%b══════════════════════════════════════════════════════════════════════%b\n' "$C" "$N"; }
pause() { echo; read -r -p 'Presiona Enter para continuar... ' _; }
status() {
  if [[ -s "$state_dir/udpx.json" ]] && systemctl is-active --quiet hometunnel-udpx.service 2>/dev/null; then
    printf '%bINSTALADO Y ACTIVO%b' "$G" "$N"
  elif [[ -s "$state_dir/udpx.json" ]]; then printf '%bINSTALADO, INACTIVO%b' "$Y" "$N"
  else printf '%bNO INSTALADO%b' "$R" "$N"; fi
}
run_action() {
  local label="$1"; shift
  echo; printf '%b%s%b\n' "$B" "$label" "$N"
  if "$@"; then printf '\n%bOperación terminada.%b\n' "$G" "$N"; else printf '\n%bLa operación falló. Revisa el mensaje anterior.%b\n' "$R" "$N"; fi
  pause
}

while true; do
  clear 2>/dev/null || true
  line
  printf '                 %bUDPX · ADMINISTRADOR DE INSTALACIÓN%b\n' "$B" "$W"
  printf '                 Estado: '; status; echo
  line
  printf '  %b[01]%b Instalar o actualizar UDPX\n' "$Y" "$N"
  printf '  %b[02]%b Auditar instalación y puerto 1707\n' "$Y" "$N"
  printf '  %b[03]%b Mostrar datos para la aplicación Gen\n' "$Y" "$N"
  printf '  %b[04]%b Desinstalar UDPX\n' "$Y" "$N"
  printf '  %b[00]%b Salir\n' "$Y" "$N"
  line
  read -r -p '  Elige una opción: ' choice || exit 0
  case "$choice" in
    1|01) run_action 'Instalando o actualizando UDPX…' bash "$script_dir/udpx-manage.sh" install ;;
    2|02) run_action 'Revisando servicio, clave, backend y puerto…' bash "$script_dir/udpx-1707.sh" audit ;;
    3|03) run_action 'Datos públicos para Gen:' bash "$script_dir/udpx-manage.sh" details ;;
    4|04)
      read -r -p '¿Desinstalar UDPX? Se conservará la clave; si hay una reserva 1707, primero debes revertirla. [s/N] ' confirm
      if [[ "$confirm" == [sS] || "$confirm" == [sS][iI] ]]; then run_action 'Desinstalando UDPX…' bash "$script_dir/udpx-manage.sh" uninstall; fi ;;
    0|00) exit 0 ;;
    *) printf '\n%bOpción no válida.%b\n' "$R" "$N"; sleep 1 ;;
  esac
done
