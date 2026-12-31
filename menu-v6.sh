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
back_item() { printf '  [%b00%b] Volver\n' "$YELLOW" "$NC"; }
port_row() { printf '  %b• %-12s%b %b%-22s%b %b• %-12s%b %b%s%b\n' "$WHITE" "$1" "$NC" "$GREEN" "$2" "$NC" "$WHITE" "$3" "$NC" "$GREEN" "$4" "$NC"; }
pause() { echo; read -r -p 'Presiona Enter para continuar... ' _; }
ask_account() { read -r -p 'Usuario: ' account; read -r -p 'Vigencia (días): ' validity; }
primary_domain() { jq -r '.primaryDomain' "$state_dir/routes.json"; }
load_service_options() { [[ -r "$state_dir/service-options.env" ]] && source "$state_dir/service-options.env"; }
load_runtime() { [[ -r "$state_dir/runtime.env" ]] && source "$state_dir/runtime.env"; export V6_CERT_FILE="${V6_CERT_FILE:-${V6_STORED_CERT_FILE:-}}" V6_KEY_FILE="${V6_KEY_FILE:-${V6_STORED_KEY_FILE:-}}"; }
pick_account_rows() {
  local rows="$1" label="$2" choice count i
  account= identity= selected_local=
  count="$(jq -er 'length' <<<"$rows")" || { echo 'No se pudo leer la lista de cuentas.'; return 1; }
  ((count > 0)) || { echo "No hay cuentas de $label disponibles."; pause; return 1; }
  menu_title "SELECCIONAR CUENTA $label"
  for ((i=0; i<count; i++)); do item "$((i+1))" "$(jq -r --argjson i "$i" '.[$i].label' <<<"$rows")"; done
  back_item
  read_menu_option choice '  ► Selecciona una cuenta: ' || return 1
  [[ $choice != 0 ]] || return 1
  if [[ ! $choice =~ ^[0-9]{1,9}$ ]] || ((choice < 1 || choice > count)); then
    echo 'Selección no válida. Regresando al menú de cuentas.'; return 1
  fi
  account="$(jq -r --argjson i "$((choice-1))" '.[$i].account' <<<"$rows")"
  identity="$(jq -r --argjson i "$((choice-1))" '.[$i].identity // empty' <<<"$rows")"
  selected_local="$(jq -r --argjson i "$((choice-1))" '.[$i].local // false' <<<"$rows")"
}
pick_account_store() {
  local rows
  rows="$(jq -c --arg field "${2:-name}" '[.[] | {account:.[$field],label:.[$field]}]' "$1")" || { echo 'No se pudo leer la lista de cuentas.'; return 1; }
  pick_account_rows "$rows" "${3:-Cuenta}"
}
pick_ssh_account() {
  local rows
  rows="$(python3 "$script_dir/ssh-account-types.py" "$state_dir/ssh-users.json" | jq -c --arg kind "$1" '[.[] | select(.accountType == $kind) | {account:.name,label:(.name + " | vence " + .expiresAt)}]')" || { echo 'No se pudo leer la lista de cuentas SSH.'; return 1; }
  pick_account_rows "$rows" "$1"
}
pick_certificate() {
  local rows count
  if ! rows="$(bash "$script_dir/app-ssh-auth.sh" choices "$1")"; then
    echo 'No se pudieron cargar las cuentas con certificado. Revisa el error anterior.'; pause; return 1
  fi
  count="$(jq -er 'if type == "array" then length else error("invalid account list") end' <<<"$rows")" || { echo 'La lista de cuentas con certificado no es válida.'; pause; return 1; }
  if ((count == 0)); then
    case "$1" in
      renew) echo 'No hay paquetes de certificados emitidos localmente para renovar.'
        echo 'Las autorizaciones compartidas deben renovarse en el VPS que emitió el certificado original.'
        echo 'Si este VPS lo emitió, puede faltar su paquete privado o quizá se eliminó la cuenta.' ;;
      gen) echo 'No hay paquetes activos de certificados emitidos localmente para exportar. Expórtalo desde el VPS emisor.' ;;
      shared-revoke) echo 'No hay autorizaciones compartidas activas para eliminar.' ;;
      *) echo 'No hay identidades de certificado coincidentes.' ;;
    esac
    pause; return 1
  fi
  pick_account_rows "$rows" Certificate
}


show_dns_transport_ports() {
  local slipstream_display='No instalado' masterdns_display='No instalado' icmp_display='No instalado'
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
  port_row 'VayDNS:' '53 UDP backend' 'Slipstream:' "$slipstream_display"
  port_row 'MasterDNS:' "$masterdns_display" 'ICMP + SSH:' "$icmp_display"
}

show_ports() {
  local server_ip os_name arch cores now ram cpu buffer idle idle2 total total2 work
  server_ip="$(PATH="$PATH:/usr/sbin:/sbin" detected_vps_ipv4 2>/dev/null)" || server_ip=''
  if [[ -z $server_ip ]]; then
    server_ip="$(hostname -I 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^127\./) {print $i; exit}}')"
  fi
  server_ip="${server_ip:-No detectada}"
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
  printf '  %b%-7s%b %-18s  %b%-6s%b %-12s  %b%-7s%b %bEN LÍNEA%b\n' "$WHITE" "IP:" "$NC" "$server_ip" "$WHITE" "Hora:" "$NC" "$now" "$WHITE" "Estado:" "$NC" "$GREEN" "$NC"
  printf '%b------------------------------ PUERTOS Y PROTOCOLOS ------------------------------%b\n' "$RED" "$NC"
  port_row 'SSH:' '22 , 143' 'DNSTT:' '53 UDP'
  port_row 'SSL:' '443' 'SSH WS TLS:' '443'
  port_row 'SSH Payload:' '80, 8080, 8880' 'Hysteria 2:' '443 UDP'
  port_row 'SSH WS:' '80,8080,8880,2082,2086' 'BadVPN:' '7300 TCP'
  port_row 'Hysteria 1:' '20000-50000' 'ZiVPN:' '6000-19999'
  local socksip_display='1195-3999 UDP'
  if [[ -s "$state_dir/udpx-1707-reservation.json" ]] && jq -e '.schema == 1 and .owner == "eng-udpx-1707" and .port == 1707' "$state_dir/udpx-1707-reservation.json" >/dev/null 2>&1; then
    socksip_display='1195-1706,1708-3999 UDP'
  fi
  port_row 'UDPCustom:' '50001-65535 UDP' 'SocksIP:' "$socksip_display"
  port_row 'OpenVPN:' '1194 TCP/UDP' 'OVPN SSL:' '8433'
  local fastdns_port='' udpx_port='' fastdns_display='No instalado' udpx_display='No instalado'
  if [[ -s "$state_dir/fastdns.json" ]]; then
    fastdns_port="$(jq -r '.port // empty' "$state_dir/fastdns.json")"
    [[ $fastdns_port =~ ^[0-9]+$ ]] && fastdns_display="$fastdns_port UDP"
  fi
  if [[ -s "$state_dir/udpx.json" ]]; then
    udpx_port="$(jq -r '.port // empty' "$state_dir/udpx.json")"
    [[ $udpx_port =~ ^[0-9]+$ ]] && udpx_display="$udpx_port UDP"
  fi
  if [[ -n $fastdns_port || -n $udpx_port ]]; then
    port_row 'FAST DNS:' "$fastdns_display" 'UDPx:' "$udpx_display"
  fi
  port_row 'OVPN WS:' '80,8080,8880,443 TLS' 'WireGuard:' '4000 UDP'
  if [[ -s "$state_dir/xray-settings.json" ]]; then
    local shadowsocks_port
    port_row 'Xray TLS:' '443 TCP' 'REALITY:' '443 TCP'
    shadowsocks_port="$(jq -r '.shadowsocks.port // empty' "$state_dir/xray-settings.json")"
    if [[ $shadowsocks_port =~ ^[0-9]+$ ]]; then port_row 'gRPC TLS:' '443 TCP' 'SS2022:' "$shadowsocks_port TCP"; fi
  fi
  local bhttp_label='BHTTP:'
  [[ ! -s "$state_dir/bhttp2-state.json" ]] || bhttp_label='BHTTP v1/v2:'
  local hcr_display hcr_ntls='No instalado' hcr_tls='No instalado'
  if [[ -r "$state_dir/hcr.env" ]]; then
    hcr_ntls="$(source "$state_dir/hcr.env"; printf '%s NTLS' "${HCR_PORT:-8881}")"
  fi
  if [[ -r "$state_dir/hcr-tls.env" ]]; then
    hcr_tls="$(source "$state_dir/hcr-tls.env"; printf '%s TLS' "${HCR_TLS_PORT:-8444}")"
  fi
  if [[ $hcr_ntls == 'No instalado' ]]; then
    hcr_display="$hcr_tls"
  elif [[ $hcr_tls == 'No instalado' ]]; then
    hcr_display="$hcr_ntls"
  else
    hcr_display="$hcr_ntls / $hcr_tls"
  fi
  port_row "$bhttp_label" "$(if [[ -r "$state_dir/bhttp.env" ]]; then source "$state_dir/bhttp.env"; ports="${BHTTP_PORTS:-$BHTTP_PORT}"; printf '%s TCP' "${ports// /, }"; else printf 'no instalado'; fi)" 'HCR:' "$hcr_display"
  show_dns_transport_ports
  printf '%b----------------------------- RECURSOS DEL SISTEMA -----------------------------%b\n' "$RED" "$NC"
  printf '  %bRAM usada:%b  %-15s  %bCPU usada:%b  %-13s  %bBuffer:%b  %s\n' "$WHITE" "$NC" "$ram" "$WHITE" "$NC" "$cpu" "$WHITE" "$NC" "$buffer"
  line
}

wireguard_menu() {
  while true; do
    clear; menu_title 'ADMINISTRAR CUENTAS WIREGUARD'
    item 1 'Crear cuenta WireGuard'; item 2 'Renovar cuenta WireGuard'; item 3 'Eliminar cuenta WireGuard'; item 4 'Listar cuentas WireGuard'; item 5 'Mostrar enlace WireGuard'; item 6 'Mostrar configuración de cliente WireGuard'; item 7 'Eliminar cuentas vencidas'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) ask_account; bash "$script_dir/wireguard-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then read -r -p 'Vigencia (días): ' validity; bash "$script_dir/wireguard-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then bash "$script_dir/wireguard-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/wireguard-accounts.sh" list; pause ;;
      5) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then bash "$script_dir/wireguard-accounts.sh" link "$account"; pause; fi ;;
      6) if pick_account_store "$state_dir/wireguard-users.json" name WireGuard; then bash "$script_dir/wireguard-accounts.sh" config "$account"; pause; fi ;;
      7) bash "$script_dir/wireguard-accounts.sh" cleanup; pause ;;
      0) return ;; *) echo 'Opción no válida.'; sleep 1 ;;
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
    clear; menu_title 'CUENTAS OPENVPN CON CERTIFICADO'
    item 1 'Crear certificado único para dispositivo'
    item 2 'Renovar certificado'
    item 3 'Revocar certificado y sus sesiones activas'
    item 4 'Listar cuentas con certificado'
    item 5 'Exportar paquete privado de certificado para Gen'
    item 6 'Eliminar cuenta con certificado'
    back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) read -r -p 'Nombre del dispositivo/cuenta: ' account; read -r -p 'Vigencia (días): ' validity; bash "$script_dir/openvpn-certificates.sh" create "$account" "$validity"; pause ;;
      2) if pick_openvpn_certificate; then read -r -p 'Nueva vigencia (días): ' validity; bash "$script_dir/openvpn-certificates.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_openvpn_certificate; then bash "$script_dir/openvpn-certificates.sh" revoke "$account"; pause; fi ;;
      4) bash "$script_dir/openvpn-certificates.sh" list; pause ;;
      5) if pick_openvpn_certificate; then echo 'PRIVADO: el paquete incluye la clave privada única del cliente. Cópialo solo a tu Gen protegido.'; bash "$script_dir/openvpn-certificates.sh" export "$account"; pause; fi ;;
      6) if pick_openvpn_certificate; then read -r -p '¿Revocar, desconectar y eliminar esta cuenta con certificado? [s/N] ' confirm; [[ "$confirm" =~ ^[Ss]$ ]] && bash "$script_dir/openvpn-certificates.sh" delete "$account"; pause; fi ;;
      0) return ;; *) echo 'Opción no válida.'; sleep 1 ;;
    esac
  done
}

openvpn_menu() {
  while true; do
    clear; menu_title 'ADMINISTRAR CUENTAS OPENVPN'
    item 1 'Crear cuenta OpenVPN'; item 2 'Renovar cuenta OpenVPN'; item 3 'Restablecer contraseña OpenVPN'; item 4 'Eliminar cuenta OpenVPN'; item 5 'Listar cuentas OpenVPN'; item 6 'Mostrar datos del generador'; item 7 'Mostrar perfil .ovpn genérico'; item 8 'Eliminar cuentas OpenVPN vencidas'; item 9 'Crear/actualizar perfil FastDNS con certificado'; item 10 'Mostrar datos de UDPx para Gen'; item 11 'Administrar cuentas con certificado OpenVPN'; item 12 'Crear perfil .ovpn especial UDPX'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) ask_account; V6_DOMAIN="$(primary_domain)" bash "$script_dir/openvpn-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then read -r -p 'Vigencia en días: ' validity; bash "$script_dir/openvpn-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then bash "$script_dir/openvpn-accounts.sh" reset-password "$account"; pause; fi ;;
      4) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then bash "$script_dir/openvpn-accounts.sh" delete "$account"; pause; fi ;;
      5) bash "$script_dir/openvpn-accounts.sh" list; pause ;;
      6) bash "$script_dir/openvpn-accounts.sh" generator; pause ;;
      7) cat /etc/openvpn/client-template.ovpn 2>/dev/null || echo 'OpenVPN no está instalado.'; pause ;;
      8) bash "$script_dir/openvpn-accounts.sh" cleanup; pause ;;
      9) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then read -r -p 'Vigencia del perfil FastDNS en días: ' validity; bash "$script_dir/openvpn-accounts.sh" fastdns-profile "$account" "$validity"; pause; fi ;;
      10) bash "$script_dir/udpx-manage.sh" details; pause ;;
      11) openvpn_certificate_menu ;;
      12) if pick_account_store "$state_dir/openvpn-users.json" name OpenVPN; then read -r -p "HWID del dispositivo [${account}-device-1]: " hwid; hwid="${hwid:-${account}-device-1}"; bash "$script_dir/udpx-manage.sh" profile "$account" "$hwid"; pause; fi ;;
      0) return ;; *) echo 'Opción no válida.'; sleep 1 ;;
    esac
  done
}

hysteria1_menu() {
  while true; do
    clear; menu_title 'ADMINISTRAR CUENTAS HYSTERIA 1'
    item 1 'Crear cuenta Hysteria 1'
    item 2 'Renovar cuenta Hysteria 1'
    item 3 'Eliminar cuenta Hysteria 1'
    item 4 'Listar cuentas Hysteria 1'
    item 5 'Editar velocidades de Hysteria 1'
    back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) ask_account; load_service_options; read -r -p 'Contraseña (Enter para generar una): ' password; V6_DOMAIN="$(primary_domain)" bash "$script_dir/hysteria1-accounts.sh" create "$account" "$validity" "${password:-$(openssl rand -hex 12)}"; unset password; pause ;;
      2) if pick_account_store "$state_dir/hysteria1-users.json" name 'Hysteria 1'; then read -r -p 'Vigencia (días): ' validity; bash "$script_dir/hysteria1-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/hysteria1-users.json" name 'Hysteria 1'; then bash "$script_dir/hysteria1-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/hysteria1-accounts.sh" list; pause ;;
      5) read -r -p 'Subida en Mbps: ' up; read -r -p 'Descarga en Mbps: ' down; bash "$script_dir/hysteria1-accounts.sh" speed "$up" "$down"; pause ;;
      0) return ;;
      *) echo 'Opción no válida.'; sleep 1 ;;
    esac
  done
}

hysteria2_menu() {
  while true; do
    clear; menu_title 'ADMINISTRAR CUENTAS HYSTERIA 2'
    item 1 'Crear cuenta Hysteria 2'; item 2 'Renovar cuenta Hysteria 2'; item 3 'Eliminar cuenta Hysteria 2'; item 4 'Listar cuentas Hysteria 2'; item 5 'Mostrar enlace Hysteria 2'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) ask_account; load_service_options; V6_DOMAIN="$(primary_domain)" bash "$script_dir/hysteria2-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/hysteria2-users.json" name 'Hysteria 2'; then read -r -p 'Vigencia (días): ' validity; bash "$script_dir/hysteria2-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/hysteria2-users.json" name 'Hysteria 2'; then bash "$script_dir/hysteria2-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/hysteria2-accounts.sh" list; pause ;;
      5) if pick_account_store "$state_dir/hysteria2-users.json" name 'Hysteria 2'; then bash "$script_dir/hysteria2-accounts.sh" uri "$account"; pause; fi ;;
      0) return ;; *) echo 'Opción no válida.'; sleep 1 ;;
    esac
  done
}

settings_menu() {
  clear
  menu_title 'CONFIGURACIÓN DE DOMINIO Y OFUSCACIÓN'
  echo
  bash "$script_dir/service-options-v6.sh"
  pause
}

zivpn_menu() {
  while true; do
    clear
    menu_title 'ADMINISTRAR CUENTAS ZIVPN'
    item 1 'Crear cuenta'
    item 2 'Renovar cuenta'
    item 3 'Eliminar cuenta'
    item 4 'Listar cuentas'
    back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) read -r -p 'Contraseña / usuario: ' account; read -r -p 'Vigencia (días): ' validity; V6_DOMAIN="$(primary_domain)" bash "$script_dir/zivpn-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_account_store "$state_dir/zivpn-users.json" password ZiVPN; then read -r -p 'Vigencia (días): ' validity; V6_DOMAIN="$(primary_domain)" bash "$script_dir/zivpn-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_account_store "$state_dir/zivpn-users.json" password ZiVPN; then bash "$script_dir/zivpn-accounts.sh" delete "$account"; pause; fi ;;
      4) bash "$script_dir/zivpn-accounts.sh" list; pause ;;
      0) return ;;
      *) echo 'Opción no válida.'; sleep 1 ;;
    esac
  done
}
utilities_menu() {
  while true; do
    clear; menu_title 'UTILIDADES DEL SISTEMA'
    item 1 'Estado de BBR'; item 2 'Activar BBR nativo del kernel'; item 3 'Comprobar región de Netflix / streaming'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in 1) bash "$script_dir/utilities-v6.sh" status; pause;; 2) bash "$script_dir/utilities-v6.sh" enable-bbr; pause;; 3) bash "$script_dir/utilities-v6.sh" netflix; pause;; 0) return;; *) printf '%bOpción no válida.%b\n' "$RED" "$NC"; sleep 1;; esac
  done
}
maintenance_menu() {
  while true; do
    clear; menu_title 'CONTROL DE SERVICIOS'
    item 1 'Reiniciar servicios SSH'; item 2 'Reiniciar servicios UDP'; item 3 'Reiniciar servicios OpenVPN'; item 4 'Reiniciar WireGuard'; item 5 'Reiniciar todos los servicios HomeTunnel'; item 6 'Crear respaldo del estado administrado'; item 7 'Eliminar cuentas administradas vencidas'; item 8 'Ver registros de protocolos'; item 9 'Iniciar servicio'; item 10 'Detener servicio'; item 11 'Estado de servicios'; item 12 'Instalar / administrar UDPx'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) bash "$script_dir/maintenance-v6.sh" restart ssh; pause;; 2) bash "$script_dir/maintenance-v6.sh" restart udp; pause;; 3) bash "$script_dir/maintenance-v6.sh" restart openvpn; pause;; 4) bash "$script_dir/maintenance-v6.sh" restart wireguard; pause;; 5) read -r -p '¿Reiniciar todos los servicios administrados? [s/N] ' confirm; [[ "$confirm" =~ ^[Ss]$ ]] && bash "$script_dir/maintenance-v6.sh" restart all; pause;; 6) bash "$script_dir/maintenance-v6.sh" backup; pause;; 7) read -r -p '¿Eliminar las cuentas administradas vencidas? [s/N] ' confirm; [[ "$confirm" =~ ^[Ss]$ ]] && bash "$script_dir/maintenance-v6.sh" cleanup; pause;; 8) protocol_logs_menu;; 9) service_state_menu start;; 10) service_state_menu stop;; 11) service_state_menu status;; 12) bash "$script_dir/udpx-menu.sh"; pause;; 0) return;; *) printf '%bOpción no válida.%b\n' "$RED" "$NC"; sleep 1;;
    esac
  done
}

service_state_menu() {
  local action="$1" selected group rows number label status
  while true; do
    clear; menu_title "${action^^} SERVICIOS"
    if rows="$(python3 "$script_dir/service-control.py" menu-status)"; then
      while IFS=$'\t' read -r number label status; do
        [[ $number =~ ^[1-9]$ ]] && item "$number" "$label [$status]"
      done <<< "$rows"
    else
      item 1 'Hysteria 1 [Desconocido]'; item 2 'Slipstream [Desconocido]'; item 3 'ZiVPN [Desconocido]'; item 4 'UDP Custom [Desconocido]'
      item 5 'Solo BHTTP v1 [Desconocido]'; item 6 'Solo BHTTP v2 [Desconocido]'; item 7 'BHTTP v1/v2 y frontend compartido [Desconocido]'
      item 8 'FAST DNS [Desconocido]'; item 9 'UDPx [Desconocido]'; item 10 'MasterDNS [Desconocido]'; item 11 'ICMP + SSH experimental [Desconocido]'
    fi
    back_item
    read_menu_option selected '  ► Selecciona un servicio: ' || return
    case "$selected" in
      1) group=hysteria1;; 2) group=slipstream;; 3) group=zivpn;; 4) group=udpcustom;;
      5) group=bhttp1;; 6) group=bhttp2;; 7) group=bhttp;; 8) group=fastdns;; 9) group=udpx;; 10) group=masterdns;; 11) group=icmp;; 0) return;; *) echo 'Opción no válida.'; continue;;
    esac
    if [[ $action == stop ]]; then echo 'Al detenerlo se desconectará este protocolo. Las cuentas y la configuración se conservarán.'; fi
    python3 "$script_dir/service-control.py" "$action" "$group"
    pause
  done
}

protocol_logs_menu() {
  while true; do
    clear; menu_title 'REGISTROS DE PROTOCOLOS (ÚLTIMAS 100 LÍNEAS)'
    item 1 'Puente SSH'; item 2 'Transportes OpenVPN'; item 3 'Hysteria 1'; item 4 'Hysteria 2'; item 5 'WireGuard'; item 6 'ZiVPN'; item 7 'SlowDNS'; item 8 'UDP Custom / BadVPN'; item 9 'SocksIP UDP'; item 10 'HCR NTLS / TLS'; item 11 'BHTTP'; item 12 'Xray'; item 13 'FAST DNS'; item 14 'UDPx'; item 15 'MasterDNS'; item 16 'ICMP + SSH'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) bash "$script_dir/maintenance-v6.sh" logs ssh; pause;; 2) bash "$script_dir/maintenance-v6.sh" logs openvpn; pause;; 3) bash "$script_dir/maintenance-v6.sh" logs hysteria1; pause;; 4) bash "$script_dir/maintenance-v6.sh" logs hysteria2; pause;; 5) bash "$script_dir/maintenance-v6.sh" logs wireguard; pause;; 6) bash "$script_dir/maintenance-v6.sh" logs zivpn; pause;; 7) bash "$script_dir/maintenance-v6.sh" logs slowdns; pause;; 8) bash "$script_dir/maintenance-v6.sh" logs udpcustom; pause;; 9) bash "$script_dir/maintenance-v6.sh" logs socksip; pause;; 10) bash "$script_dir/maintenance-v6.sh" logs hcr; pause;; 11) bash "$script_dir/maintenance-v6.sh" logs bhttp; pause;; 12) bash "$script_dir/maintenance-v6.sh" logs xray; pause;; 13) bash "$script_dir/maintenance-v6.sh" logs fastdns; pause;; 14) bash "$script_dir/maintenance-v6.sh" logs udpx; pause;; 15) bash "$script_dir/maintenance-v6.sh" logs masterdns; pause;; 16) bash "$script_dir/maintenance-v6.sh" logs icmp; pause;; 0) return;; *) printf '%bOpción no válida.%b\n' "$RED" "$NC"; sleep 1;;
    esac
  done
}

ssh_menu() {
  while true; do
    clear; menu_title 'ADMINISTRAR CUENTAS SSH'; item 1 'Crear cuenta SSH'; item 2 'Renovar cuenta SSH'; item 3 'Eliminar cuenta SSH'; item 4 'Listar cuentas SSH'; item 5 'Cuentas con certificado de la app'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in 1) ask_account; bash "$script_dir/ssh-accounts.sh" create "$account" "$validity"; pause;; 2) if pick_ssh_account password; then read -r -p 'Vigencia (días): ' validity; bash "$script_dir/ssh-accounts.sh" renew "$account" "$validity"; pause; fi;; 3) if pick_ssh_account password; then bash "$script_dir/ssh-accounts.sh" delete "$account"; pause; fi;; 4) bash "$script_dir/ssh-accounts.sh" list; pause;; 5) app_cert_menu;; 0) return;; *) echo 'Opción no válida.'; sleep 1;; esac
  done
}

app_cert_menu() {
  while true; do
    clear; menu_title 'CUENTAS CON CERTIFICADO DE LA APP'
    item 1 'Crear cuenta con certificado'; item 2 'Renovar cuenta con certificado'; item 3 'Revocar cuenta con certificado'; item 4 'Listar cuentas con certificado'; item 5 'Exportar certificado para Gen'; item 6 'Mostrar detalles de conexión del certificado'; item 7 'Exportar autorización compartida para otro VPS'; item 8 'Pegar JSON de autorización compartida'; item 9 'Revocar una identidad de certificado compartida'; item 10 'Eliminar cuenta con certificado y todas sus identidades'; item 11 'Mostrar datos del proxy de este VPS (JSON público)'; item 12 'Guardar datos del proxy (pegar JSON público)'; back_item
    read_menu_option x '  ► Opción: ' || return
    case "$x" in
      1) ask_account; bash "$script_dir/certificate-accounts.sh" create "$account" "$validity"; pause ;;
      2) if pick_certificate renew; then read -r -p 'Vigencia (días): ' validity; bash "$script_dir/certificate-accounts.sh" renew "$account" "$validity"; pause; fi ;;
      3) if pick_certificate revoke; then bash "$script_dir/app-ssh-auth.sh" revoke "$account" certificate-account --identity "$identity"; pause; fi ;;
      4) bash "$script_dir/app-ssh-auth.sh" bundle-list; pause ;;
      5) if pick_certificate gen; then bash "$script_dir/app-ssh-auth.sh" bundle-export "$account"; pause; fi ;;
      6) if pick_certificate details; then if [[ $selected_local == true ]]; then bash "$script_dir/certificate-details.sh" "$account"; else bash "$script_dir/certificate-details.sh" "$account" "$identity"; fi; pause; fi ;;
      7) if pick_certificate share; then bash "$script_dir/app-ssh-auth.sh" shared-export "$account" --identity "$identity"; pause; fi ;;
      8) bash "$script_dir/app-ssh-auth.sh" shared-import --paste; pause ;;
      9) if pick_certificate shared-revoke; then bash "$script_dir/app-ssh-auth.sh" revoke "$account" certificate-account --identity "$identity"; pause; fi ;;
      10) if pick_ssh_account certificate; then read -r -p '¿Eliminar esta cuenta con certificado y TODAS sus identidades en este VPS? [s/N] ' confirm; [[ $confirm =~ ^[Ss]$ ]] && bash "$script_dir/ssh-accounts.sh" delete-certificate "$account"; pause; fi ;;
      11) bash "$script_dir/app-ssh-auth.sh" proxy-export; pause ;;
      12) bash "$script_dir/app-ssh-auth.sh" proxy-save; pause ;;
      0) return ;; *) echo 'Opción no válida.'; sleep 1 ;;
    esac
  done
}

masterdns_menu() {
  local action zone confirm
  while true; do
    clear; menu_title 'MASTERDNS (CUENTAS SSH EXISTENTES)'
    item 1 'Configurar dominio dedicado de MasterDNS'; item 2 'Exportar datos privados para Gen'
    item 3 'Auditar MasterDNS y túneles DNS existentes'; back_item
    read_menu_option action '  ► Opción: ' || return
    case "$action" in
      1) read -r -p 'Dominio dedicado de MasterDNS: ' zone
         echo 'Agrega una ruta al despachador; el frontend se reinicia brevemente. Se conservan las cuentas y las identidades de túnel.'
         read -r -p '¿Aplicar ahora? [s/N] ' confirm
         [[ $confirm =~ ^[SsYy]$ ]] && bash "$script_dir/masterdns-manage.sh" install --domain "$zone"; pause ;;
      2) bash "$script_dir/masterdns-manage.sh" export; pause ;;
      3) bash "$script_dir/masterdns-manage.sh" audit; pause ;;
      0) return ;; *) echo 'Opción no válida.' ;;
    esac
  done
}

setup_slipstream_later() {
  local primary slow confirm
  primary="$(primary_domain)" || { echo 'No se pudo leer el dominio principal instalado.'; return 1; }
  load_service_options || true
  slow="${V6_SLOWDNS_NS:-}"
  if [[ -z $primary || $primary == null || -z $slow ]]; then
    echo 'Primero configura el dominio principal existente y el nameserver de SlowDNS.'; return 1
  fi
  echo 'Usa una delegación NS independiente de Slipstream hacia el hostname DNS de este VPS.'
  echo 'La configuración reinicia brevemente el frontend DNS compartido. Se conservan las cuentas y las identidades de túnel.'
  read -r -p '¿Configurar Slipstream ahora? [s/N] ' confirm || return
  [[ $confirm =~ ^[SsYy]$ ]] || return 0
  bash "$script_dir/offer-slipstream.sh" "$primary" "$slow" ''
}

setup_icmp_later() {
  local address confirm
  address="$(icmp_setup_address "$state_dir")" || { echo 'No se pudo determinar la IPv4 para ICMP; no se realizó la configuración.'; return 1; }
  echo "ICMP usará automáticamente esta IPv4 del VPS: $address"
  echo 'ICMP usa las cuentas SSH existentes. No requiere dominio ni puerto TCP/UDP público.'
  read -r -p '¿Configurar ICMP + SSH ahora? [s/N] ' confirm || return
  [[ $confirm =~ ^[SsYy]$ ]] || return 0
  bash "$script_dir/icmp-manage.sh" install --listen "$address"
}

optional_protocols_menu() {
  local action rows number label status slip_status master_status icmp_status
  while true; do
    slip_status=Desconocido; master_status=Desconocido; icmp_status=Desconocido
    [[ -e "$state_dir/masterdns.json" ]] || master_status="No instalado"
    [[ -e "$state_dir/icmp.json" ]] || icmp_status="No instalado"
    if rows="$(python3 "$script_dir/service-control.py" menu-status)"; then
      while IFS=$'\t' read -r number label status; do
        case "$label" in
          Slipstream) slip_status="$status" ;;
          MasterDNS) master_status="$status" ;;
          'ICMP + SSH experimental') icmp_status="$status" ;;
        esac
      done <<< "$rows"
    fi
    clear; menu_title 'CONFIGURACIÓN DE PROTOCOLOS OPCIONALES'
    item 1 "Configurar Slipstream [$slip_status]"
    item 2 "Configurar MasterDNS / datos para Gen [$master_status]"
    item 3 "Configurar ICMP + SSH [$icmp_status]"
    item 4 'Mostrar certificado público / datos de Slipstream para Gen'
    item 5 'Mostrar datos de ICMP para Gen'
    echo '  ¿Ya está instalado? Usa Control de servicios para iniciarlo o detenerlo.'
    back_item
    read_menu_option action '  ► Opción: ' || return
    case "$action" in
      1) setup_slipstream_later; pause ;;
      2) if [[ -s "$state_dir/dns-dispatch-state.json" ]]; then masterdns_menu
         else echo 'Primero configura Slipstream con la opción 01; MasterDNS necesita su despachador compartido.'; pause; fi ;;
      3) setup_icmp_later; pause ;;
      4) bash "$script_dir/dns-dispatch.sh" export; pause ;;
      5) bash "$script_dir/icmp-manage.sh" export; pause ;;
      0) return ;; *) echo 'Opción no válida.' ;;
    esac
  done
}

home_tunnel_app_summary() {
  local ip
  load_service_options
  ip="$(curl -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}')"
  menu_title 'DATOS PARA LA APP HOME TUNNEL'
  printf '  %bIP del servidor:%b    %s\n' "$BOLD" "$NC" "$ip"
  printf '  %bSSH:%b                %s:22  (cuentas: menú 01)\n' "$BOLD" "$NC" "$ip"
  printf '  %bDNSTT / SlowDNS:%b    UDP 53 -> SSH 22\n' "$BOLD" "$NC"
  printf '  %bZiVPN / ZIUDP:%b      %s:5667  (cuentas: menú 06)\n' "$BOLD" "$NC" "$ip"
  printf '  %bContraseña ZiVPN:%b   %s\n' "$BOLD" "$NC" "${V6_ZIVPN_PASSWORD:-}"
  printf '  %bOfuscación ZiVPN:%b   %s\n' "$BOLD" "$NC" "${V6_ZIVPN_OBFS:-}"
  printf '  %bHysteria 2:%b         UDP 443  (menú 03)\n' "$BOLD" "$NC"
  printf '  %bOpenVPN:%b            UDP 1194 (%s)\n' "$BOLD" "$NC" "$state_dir"
  printf '  %bXray:%b               TCP 443 VLESS Reality (menú 07)\n' "$BOLD" "$NC"
  echo
  echo 'Copia estos valores solo desde tu terminal segura; son credenciales.'
}

while true; do
  load_runtime
  clear
  show_ports
  echo
  item 1 'Administrar cuentas SSH (SSH / SlowDNS / UDP Custom / SocksIP)'
  item 2 'Administrar cuentas Hysteria 1 (UDP)'
  item 3 'Administrar cuentas Hysteria 2 (UDP)'
  item 4 'Administrar cuentas WireGuard (UDP)'
  item 5 'Administrar cuentas OpenVPN (OpenVPN3)'
  item 6 'Administrar cuentas ZiVPN (UDP)'
  item 7 'Administrar cuentas Xray (VLESS / VMess / Trojan / Shadowsocks)'
  item 8 'Ver conexiones activas'
  item 9 'Control de servicios (iniciar / detener / reiniciar)'
  item 10 'Crear respaldo de HomeTunnel'
  item 11 'Utilidades del sistema (BBR / Netflix)'
  item 12 'Configuración avanzada (dominio / ofuscación)'
  item 13 'Reiniciar servidor'
  item 14 'Configurar protocolos opcionales (Slipstream / MasterDNS / ICMP)'
  item 15 'Datos para la app Home Tunnel (resumen de conexión)'
  printf '  [%b00%b] %bSalir%b\n' "$RED" "$NC" "$BOLD" "$NC"
  echo
  read_menu_option choice '  ► Selecciona una opción: ' || exit 0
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
    13) read -r -p '¿Reiniciar el servidor ahora? [s/N] ' confirm; [[ "$confirm" =~ ^[Ss]$ ]] && reboot ;;
    14) optional_protocols_menu ;;
    15) home_tunnel_app_summary; pause ;;
    0) exit 0 ;;
    *) echo 'Opción no válida.'; sleep 1 ;;
  esac
done
