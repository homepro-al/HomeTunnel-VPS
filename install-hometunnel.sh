#!/usr/bin/env bash
# Fresh-server HomeTunnel installer for the Debian and Ubuntu releases listed below.
# It installs prerequisites, configures TLS and the selected protocols,
# then enables all HomeTunnel-managed services for boot.
set -euo pipefail

repo_url='https://github.com/homepro-al/HomeTunnel-VPS.git'
repo_dir=/root/HomeTunnel-VPS
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
state_dir=/etc/hometunnel-v6

die() { printf 'Instalador de HomeTunnel: %s\n' "$*" >&2; exit 1; }
note() { printf '\n==> %s\n' "$*"; }
valid_host() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]; }
valid_token() { [[ "$1" =~ ^[A-Za-z0-9._-]{12,128}$ ]]; }
valid_zivpn_password() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; }
random_token() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex 16
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then tr -d '-\n' </proc/sys/kernel/random/uuid
  else od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
  fi
}
ask() {
  local value
  if [[ -n "$2" ]]; then read -r -e -p "$1 [$2]: " -i "$2" value
  else read -r -p "$1: " value
  fi
  printf '%s' "${value:-$2}"
}

[[ $EUID -eq 0 ]] || die 'ejecuta como root'

[[ -r /etc/os-release ]] || die 'no se pudo identificar el sistema operativo'
# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
  debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:25.04|ubuntu:25.10) ;;
  *) die 'los sistemas compatibles son Debian 12/13 y Ubuntu 22.04/24.04/25.04/25.10' ;;
esac

# The one-line raw GitHub invocation runs a copy without the companion files.
# Bootstrap the complete, reviewable repository before doing any installation.
if [[ ! -f "$script_dir/install-v6.sh" ]]; then
  command -v apt-get >/dev/null || die 'se requiere apt-get'
  note 'Descargando el repositorio de HomeTunnel'
  apt-get -o APT::Update::Error-Mode=any update
  DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl git
  if [[ -d "$repo_dir/.git" ]]; then
    [[ "$(git -C "$repo_dir" remote get-url origin)" == "$repo_url" ]] || die "el origen del repositorio no coincide con $repo_url"
    git -C "$repo_dir" pull --ff-only origin main
  elif [[ -e "$repo_dir" ]]; then
    die "$repo_dir ya existe, pero no es un repositorio Git de HomeTunnel"
  else
    git clone --depth 1 "$repo_url" "$repo_dir"
  fi
  exec bash "$repo_dir/install-hometunnel.sh" --from-repository
fi

note 'Configuración de HomeTunnel para un servidor nuevo'
printf 'Se recomienda Cloudflare DNS-01 para obtener un certificado de confianza pública. Deja el token vacío para usar un certificado autofirmado.\n\n'
# A retry after an interrupted fresh installation must preserve generated UDP
# credentials when the corresponding prompt is left blank.
if [[ -r "$state_dir/service-options.env" ]]; then
  # shellcheck disable=SC1090
  source "$state_dir/service-options.env"
fi
previous_zivpn_password="${V6_ZIVPN_PASSWORD:-}"
previous_hy2_password="${V6_HYSTERIA2_OBFS:-}"
domain="$(ask 'Dominio principal' '')"
valid_host "$domain" || die 'el dominio principal no es válido'
email="${HOMETUNNEL_LETSENCRYPT_EMAIL:-TU_CORREO@ejemplo.com}"
read -r -s -p 'Token de la API DNS de Cloudflare (vacío para autofirmado): ' cf_token
printf '\n'
if [[ -n $cf_token ]]; then
  valid_token "$cf_token" || die 'el token de la API de Cloudflare no es válido'
  [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] ||
    die 'define HOMETUNNEL_LETSENCRYPT_EMAIL con tu correo de contacto ACME para Cloudflare DNS-01'
fi

slowdns_ns="$(ask 'Nameserver de SlowDNS' "ns-$domain")"
valid_host "$slowdns_ns" || die 'el nameserver de SlowDNS no es válido'
# Optional DNS/ICMP transports use the same tested explicit managers as live VPS
# setup. DNSTT (and its VayDNS UDP/DoT compatibility) is always installed.
source "$script_dir/fresh-transport-options.sh"
fresh_transport_choices
slipstream_ns=''
masterdns_ns=''
icmp_ip=''
if [[ $install_slipstream == 1 ]]; then
slipstream_default="${V6_SLIPSTREAM_DOMAIN:-slip-$domain}"
if [[ -s "$state_dir/dns-dispatch-state.json" ]]; then
  slipstream_default="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["slipDomain"])' "$state_dir/dns-dispatch-state.json")"
fi
slipstream_ns="$(ask 'Nameserver de Slipstream (independiente de SlowDNS)' "$slipstream_default")"
valid_host "$slipstream_ns" || die 'el nameserver de Slipstream no es válido'
[[ "$slipstream_ns" != "$slowdns_ns" && "$slipstream_ns" != *."$slowdns_ns" && "$slowdns_ns" != *."$slipstream_ns" ]] || die 'los dominios de Slipstream y SlowDNS no deben traslaparse'
fi
if [[ $install_masterdns == 1 ]]; then
  masterdns_default="${V6_MASTERDNS_DOMAIN:-master-$domain}"
  if [[ -s "$state_dir/masterdns.json" ]]; then
    masterdns_default="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["domain"])' "$state_dir/masterdns.json")"
  fi
  masterdns_ns="$(ask 'Nameserver de MasterDNS (dominio delegado independiente)' "$masterdns_default")"
  valid_host "$masterdns_ns" && [[ ${#masterdns_ns} -le 100 ]] || die 'el nameserver de MasterDNS no es válido'
  for existing_dns in "$slowdns_ns" "$slipstream_ns"; do
    [[ "$masterdns_ns" != "$existing_dns" && "$masterdns_ns" != *."$existing_dns" && "$existing_dns" != *."$masterdns_ns" ]] || die 'el dominio de MasterDNS no debe traslaparse con SlowDNS o Slipstream'
  done
fi
shared_obfs="$(ask 'Ofuscación compartida de Hysteria 1 / ZiVPN' "${V6_HYSTERIA1_OBFS:-hometunnel-9d4a7f21}")"
[[ "$shared_obfs" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die 'la ofuscación no es válida'
read -r -p 'Contraseña de ZiVPN / Hysteria 1 (visible al escribir; vacía = generar de forma segura): ' zivpn_password
if [[ -z "$zivpn_password" ]]; then zivpn_password="${previous_zivpn_password:-$(random_token)}"; fi
valid_zivpn_password "$zivpn_password" || die 'la contraseña de ZiVPN debe tener 1–64 letras, números, punto, guion bajo o guion'
read -r -s -p 'Contraseña Salamander de Hysteria 2 (vacía = generar de forma segura): ' hy2_password; printf '\n'
if [[ -z "$hy2_password" ]]; then hy2_password="${previous_hy2_password:-$(random_token)}"; fi
valid_token "$hy2_password" || die 'la contraseña de Hysteria 2 debe tener 12–128 letras, números, punto, guion bajo o guion'
enable_bbr="$(ask '¿Activar BBR nativo del kernel si está disponible? (sí/no)' 'sí')"
case "${enable_bbr,,}" in
  s|si|sí|y|yes) enable_bbr=yes ;;
  n|no) enable_bbr=no ;;
  *) die 'responde sí o no para BBR' ;;
esac

note 'Instalando dependencias del sistema'
apt-get -o APT::Update::Error-Mode=any update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  ca-certificates curl wget git jq openssl unzip tar \
  iproute2 nftables net-tools procps bind9-dnsutils cron libcrypt1 \
  nginx haproxy dropbear-bin openssh-server openvpn easy-rsa stunnel4 \
  nodejs golang-go wireguard-tools python3 python3-cryptography \
  certbot python3-certbot-dns-cloudflare

if [[ $install_icmp == 1 ]]; then
  icmp_ip="$(icmp_setup_address "$state_dir")" || die 'no se pudo seleccionar la IPv4 local para ICMP'
  [[ "$icmp_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'ICMP requiere la IPv4 de este VPS'
  printf 'ICMP usará automáticamente esta IPv4 del VPS: %s\n' "$icmp_ip"
fi

download_release_asset() {
  local owner="$1" repo="$2" tag="$3" asset="$4" digest="$5" destination="$6" actual
  curl -fL --retry 3 -o "$destination" "https://github.com/$owner/$repo/releases/download/$tag/$asset"
  actual="$(sha256sum "$destination" | awk '{print $1}')"
  [[ "$actual" == "$digest" ]] || die "falló la verificación SHA-256 de $asset"
}

install_hysteria2() {
  command -v hysteria >/dev/null 2>&1 && return
  note 'Instalando la versión verificada de Hysteria 2'
  local temp; temp="$(mktemp -d)"
  download_release_asset apernet hysteria app/v2.14.1 hysteria-linux-amd64 \
    365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115 "$temp/hysteria"
  install -m 755 "$temp/hysteria" /usr/local/bin/hysteria
  hysteria version >/dev/null
  rm -rf "$temp"
}

install_singbox() {
  command -v sing-box >/dev/null 2>&1 && return
  note 'Instalando la versión verificada de sing-box'
  local temp; temp="$(mktemp -d)"
  download_release_asset SagerNet sing-box v1.14.11 sing-box_1.14.11_linux_amd64.deb \
    804509e76b4c4b5fe75cf17c016a2f9849233f0482811e86a99097be678653e6 "$temp/sing-box.deb"
  dpkg -i "$temp/sing-box.deb" || apt-get -f install -y
  sing-box version >/dev/null
  rm -rf "$temp"
}

install_hysteria2
install_singbox

if [[ "$enable_bbr" == yes ]]; then
  note 'Configurando BBR si el kernel en ejecución lo admite'
  if sysctl net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
    cat >/etc/sysctl.d/99-hometunnel-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    sysctl -q -p /etc/sysctl.d/99-hometunnel-bbr.conf
  else
    printf 'BBR no está disponible en este kernel; se continuará sin activarlo.\n' >&2
  fi
fi

note 'Configurando el certificado TLS del dominio principal'
systemctl stop nginx haproxy 2>/dev/null || true
cert_file="/etc/letsencrypt/live/$domain/fullchain.pem"
key_file="/etc/letsencrypt/live/$domain/privkey.pem"
umask 077
if [[ -n $cf_token ]]; then
  install -d -m 700 /etc/letsencrypt
  cf_credentials=/etc/letsencrypt/cloudflare.ini
  printf 'dns_cloudflare_api_token = %s\n' "$cf_token" > "$cf_credentials"
  unset cf_token
  certbot certonly --non-interactive --agree-tos --email "$email" \
    --dns-cloudflare --dns-cloudflare-credentials "$cf_credentials" \
    --dns-cloudflare-propagation-seconds 60 --cert-name "$domain" \
    --renew-with-new-domains -d "$domain"
elif [[ ! -s $cert_file || ! -s $key_file ]]; then
  cert_dir="/etc/hometunnel-v6/self-signed/$domain"
  install -d -m 700 "$cert_dir"
  cert_file="$cert_dir/fullchain.pem"
  key_file="$cert_dir/privkey.pem"
  if [[ ! -e $cert_file && ! -e $key_file ]]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
      -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" \
      -keyout "$key_file" -out "$cert_file"
  fi
  printf 'Certificado TLS autofirmado en %s. Los clientes deben confiar en él explícitamente.\n' "$cert_file"
fi
[[ -s "$cert_file" && -s "$key_file" ]] || die 'la emisión del certificado no generó los archivos esperados'

export V6_DOMAIN="$domain" V6_CERT_FILE="$cert_file" V6_KEY_FILE="$key_file"
export V6_HYSTERIA1_OBFS="$shared_obfs" V6_HYSTERIA2_OBFS="$hy2_password"
export V6_ZIVPN_OBFS="$shared_obfs" V6_ZIVPN_PASSWORD="$zivpn_password"

note 'Configurando los servicios principales de HomeTunnel'
bash "$script_dir/install-v6.sh"
{
  printf 'V6_SLOWDNS_NS=%q\n' "$slowdns_ns"
  printf 'V6_INSTALL_SLIPSTREAM=%q\n' "$install_slipstream"
  printf 'V6_INSTALL_MASTERDNS=%q\n' "$install_masterdns"
  printf 'V6_INSTALL_ICMP=%q\n' "$install_icmp"
  printf 'V6_SLIPSTREAM_DOMAIN=%q\n' "$slipstream_ns"
  printf 'V6_MASTERDNS_DOMAIN=%q\n' "$masterdns_ns"
  printf 'V6_ICMP_IP=%q\n' "$icmp_ip"
  printf 'V6_HYSTERIA1_OBFS=%q\n' "$shared_obfs"
  printf 'V6_HYSTERIA2_OBFS=%q\n' "$hy2_password"
  printf 'V6_ZIVPN_OBFS=%q\n' "$shared_obfs"
  printf 'V6_ZIVPN_PASSWORD=%q\n' "$zivpn_password"
} > "$state_dir/service-options.env"
chmod 600 "$state_dir/service-options.env"
bash "$script_dir/render-backends.sh"
bash "$script_dir/render-routing.sh"
bash "$script_dir/validate-v6.sh"
bash "$script_dir/stage-services.sh"
V6_CONFIRM_TEST_VPS=YES V6_ALLOW_ACTIVE_V6=YES V6_FRESH_INSTALL=YES bash "$script_dir/activate-test-vps.sh"

note 'Configurando OpenVPN, WireGuard, servicios UDP e Hysteria'
bash "$script_dir/install-remaining-services.sh"
# Hysteria 1 deliberately requires the ordered UDP routing unit.  Start that
# prerequisite immediately after staging it, before creating the first H1
# account (which enables and starts the H1 service).
systemctl enable --now hometunnel-v6-udp-routing.service
if [[ -e "$state_dir/openvpn-certificate-service.json" ]]; then
  # A previous install may have completed OpenVPN before a later step failed.
  # Its services may have been started but not enabled before a reboot.
  openvpn_units=(hometunnel-openvpn-udp.service hometunnel-openvpn-tcp.service hometunnel-openvpn-certificates.timer)
  for unit in "${openvpn_units[@]}"; do
  [[ ! -e "$state_dir/stopped-services/$unit" ]] || die "el operador detuvo el requisito de OpenVPN $unit"
  done
  systemctl enable --now "${openvpn_units[@]}"
  bash "$script_dir/openvpn-certificates.sh" audit
else
  bash "$script_dir/openvpn-install.sh"
  bash "$script_dir/openvpn-certificates.sh" enable
fi
bash "$script_dir/hysteria1-install.sh"
bash "$script_dir/hysteria1-accounts.sh" speed 1000 1000
# Match the GF installation model: Hysteria 1's initial account identifier and
# its auth string are the same shared ZiVPN password. No separate test user is
# created during fresh installation.
if ! jq -e --arg name "$zivpn_password" '.[] | select(.name == $name)' "$state_dir/hysteria1-users.json" >/dev/null; then
  bash "$script_dir/hysteria1-accounts.sh" create "$zivpn_password" 365 "$zivpn_password"
else
  echo 'La cuenta inicial de Hysteria 1 ya existe; se conservará.'
fi
bash "$script_dir/hysteria2-install.sh"
if ! jq -e 'length > 0' "$state_dir/hysteria2-users.json" >/dev/null; then
  bash "$script_dir/hysteria2-accounts.sh" create default 365
fi
bash "$script_dir/slowdns-install.sh"
bash "$script_dir/zivpn-install.sh"
bash "$script_dir/udp-custom-install.sh"
bash "$script_dir/socksip-install.sh"
bash "$script_dir/bhttp-install.sh"
if [[ ${V6_INSTALL_HCR:-1} == 1 ]]; then bash "$script_dir/hcr-install.sh"; fi
if [[ ${V6_INSTALL_HCR_TLS:-1} == 1 ]]; then bash "$script_dir/hcr-tls-install.sh"; fi

# Use the same dedicated backend verified by repeated app reconnects.
# Preserve an already selected backend when resuming an interrupted install.
note 'Configurando el backend dedicado de la puerta de enlace SSH'
if [[ ! -s "$state_dir/ssh-capacity.env" ]]; then
  bash "$script_dir/apply-ssh-capacity-fix.sh"
fi
systemctl enable --now hometunnel-v6-ssh-backend.service

note 'Habilitando los puertos compartidos BHTTP v1/v2 y los transportes opcionales seleccionados'
bash "$script_dir/offer-bhttp2.sh"
fresh_transport_apply

note 'Instalando los transportes Xray VLESS, VMess y Trojan'
bash "$script_dir/xray-install.sh"

note 'Habilitando todos los servicios HomeTunnel instalados para este arranque y los siguientes'
bash "$script_dir/refresh-menu-v6.sh"
if [[ $cert_file == /etc/letsencrypt/live/* ]]; then
  systemctl enable --now certbot.timer
fi
# UDP Custom may create legacy catch-all NAT rules when its backend starts.
# Retire them only after all native replacements and backends are running,
# and install the same ordered cleanup for subsequent boots.
note 'Eliminando reglas UDP heredadas en conflicto después de iniciar los servicios'
bash "$script_dir/apply-legacy-udp-fix.sh"
bash "$script_dir/fastdns-manage.sh" install
bash "$script_dir/udpx-manage.sh" install
# Reserva 1707 para UDPX, retira el listener heredado 5455 y conserva la identidad.
bash "$script_dir/udpx-1707.sh" activate
bash "$script_dir/postflight-v6.sh"

required_units='ssh cron hometunnel-health.timer hometunnel-account-cleanup.timer hometunnel-v6-ssh-backend hometunnel-v6-dropbear hometunnel-v6-sshws hometunnel-v6-payloadgate hometunnel-v6-tlsmux hometunnel-v6-udp-routing hometunnel-v6-wireguard-nat hometunnel-openvpn-nat hometunnel-openvpn-udp hometunnel-openvpn-tcp hometunnel-openvpn-gateway hometunnel-openvpn-stunnel hometunnel-openvpn-bshield hysteria1-server hysteria2-server wg-quick@wg0 hometunnel-slowdns zivpn hometunnel-badvpn hometunnel-udp-custom hometunnel-socksip-network hometunnel-socksip nginx haproxy'
[[ $cert_file != /etc/letsencrypt/live/* ]] || required_units+=' certbot.timer'
required_units+=' hometunnel-bhttp hometunnel-bhttp2 hometunnel-bhttp-mux'
required_units+=" $(fresh_transport_units)"
required_units+=' hometunnel-fastdns hometunnel-udpx hometunnel-openvpn-certificates.timer'
if [[ ${V6_INSTALL_HCR:-1} == 1 ]]; then required_units+=' hometunnel-hcr'; fi
if [[ ${V6_INSTALL_HCR_TLS:-1} == 1 ]]; then required_units+=' hometunnel-hcr-tls'; fi
failed_units=()
required_units+=' hometunnel-firewall-migration'
required_units+=' hometunnel-xray hometunnel-xray-cleanup.timer'
for unit in $required_units; do
  if ! systemctl is-active --quiet "$unit" || ! systemctl is-enabled --quiet "$unit"; then failed_units+=("$unit"); fi
done
[[ ${#failed_units[@]} -eq 0 ]] || die "no se pudieron iniciar estos servicios: ${failed_units[*]}"

printf '\nInstalación de HomeTunnel terminada. Menú: hometunnel-v6-menu\n'
printf 'Dominio principal: %s\nNS de SlowDNS: %s (DNSTT / VayDNS UDP y DoT)\n' "$domain" "$slowdns_ns"
[[ $install_slipstream != 1 ]] || printf 'NS de Slipstream: %s\n' "$slipstream_ns"
[[ $install_masterdns != 1 ]] || printf 'NS de MasterDNS: %s\n' "$masterdns_ns"
[[ $install_icmp != 1 ]] || printf 'ICMP + SSH: %s\n' "$icmp_ip"

# Default is no. This optional standalone UI never pairs remote servers or
# enables central mode; it reuses the primary domain certificate issued above.
bash "$script_dir/offer-panel.sh"
