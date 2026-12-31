#!/usr/bin/env bash
# Interactive, root-only settings for protocol link rendering.  This script
# never changes a listener or a certificate; installers consume these values.
set -euo pipefail

state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
routes="$state_dir/routes.json"
options="$state_dir/service-options.env"

die() { echo "Opciones de servicios v6: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die 'ejecuta como root'
[[ -s "$routes" ]] || die 'ejecuta primero install-v6.sh'
command -v jq >/dev/null 2>&1 || die 'instala jq'

current_domain="$(jq -r '.primaryDomain // empty' "$routes")"
[[ -n "$current_domain" ]] || die 'falta primaryDomain'

V6_SLOWDNS_NS=''
V6_HYSTERIA1_OBFS='hometunnel-hy1'
V6_HYSTERIA2_OBFS=''
V6_ZIVPN_OBFS='hometunnel-zivpn'
V6_ZIVPN_PASSWORD=''
[[ -r "$options" ]] && source "$options"

valid_hostname() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]; }
valid_token() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; }
random_token() { openssl rand -hex 12; }
ask() {
  local label="$1" current="$2" answer
  read -r -e -p "$label [$current]: " -i "$current" answer
  printf '%s' "${answer:-$current}"
}

echo '═══ OPCIONES DE SERVICIOS Y ENLACES DE HOMETUNNEL ═══'
echo
echo 'Escribe 0 o 00 en el campo de dominio para volver.'
read -r -e -p "Dominio principal (debe seguir siendo $current_domain porque el certificado actual está asociado): " -i "$current_domain" domain
[[ "$domain" == 0 || "$domain" == 00 ]] && exit 0
domain="${domain:-$current_domain}"
valid_hostname "$domain" || die 'dominio no válido'
[[ "$domain" == "$current_domain" ]] || die 'para migrar el dominio se necesita un certificado correspondiente y ejecutar install-v6.sh explícitamente; no se hicieron cambios'

ns="$(ask 'Nameserver de SlowDNS (metadatos hasta instalar SlowDNS)' "${V6_SLOWDNS_NS:-ns-$domain}")"
valid_hostname "$ns" || die 'nameserver de SlowDNS no válido'
shared_obfs="$(ask 'Ofuscación compartida de Hysteria 1 / ZiVPN' "${V6_HYSTERIA1_OBFS:-$V6_ZIVPN_OBFS}")"
valid_token "$shared_obfs" || die 'la ofuscación compartida solo puede incluir letras, números, punto, guion bajo o guion'
hy2_default="${V6_HYSTERIA2_OBFS:-$(random_token)}"
hy2_obfs="$(ask 'Contraseña Salamander de Hysteria 2' "$hy2_default")"
valid_token "$hy2_obfs" || die 'la contraseña de Hysteria 2 solo puede incluir letras, números, punto, guion bajo o guion'
read -r -s -p 'Contraseña de ZiVPN (vacío para conservar o generar una): ' zivpn_password
echo
zivpn_password="${zivpn_password:-${V6_ZIVPN_PASSWORD:-$(random_token)}}"
valid_token "$zivpn_password" || die 'la contraseña de ZiVPN solo puede incluir letras, números, punto, guion bajo o guion'

install -d -m 700 "$state_dir"
{
  printf 'V6_SLOWDNS_NS=%q\n' "$ns"
  printf 'V6_HYSTERIA1_OBFS=%q\n' "$shared_obfs"
  printf 'V6_HYSTERIA2_OBFS=%q\n' "$hy2_obfs"
  printf 'V6_ZIVPN_OBFS=%q\n' "$shared_obfs"
  printf 'V6_ZIVPN_PASSWORD=%q\n' "$zivpn_password"
} > "$options"
chmod 600 "$options"

echo 'Se guardaron las opciones de enlaces y servicios. Vuelve a ejecutar el instalador o renderizador de Hysteria para aplicar los cambios.'
