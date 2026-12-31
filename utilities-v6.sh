#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo 'ejecuta como root' >&2; exit 1; }
action="${1:-status}"

bbr_status() {
  printf 'Kernel: %s\n' "$(uname -r)"
  printf 'Controles de congestión disponibles: %s\n' "$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo no disponible)"
  printf 'Control de congestión activo: %s\n' "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo no disponible)"
  printf 'Qdisc predeterminada: %s\n' "$(sysctl -n net.core.default_qdisc 2>/dev/null || echo no disponible)"
}

enable_bbr() {
  modprobe tcp_bbr 2>/dev/null || true
  grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control || { echo 'Este kernel no ofrece BBR.' >&2; exit 1; }
  install -d -m 755 /etc/sysctl.d
  cat >/etc/sysctl.d/99-hometunnel-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  sysctl --system >/dev/null
  [[ "$(sysctl -n net.ipv4.tcp_congestion_control)" == bbr ]] || { echo 'No se pudo activar BBR.' >&2; exit 1; }
  echo 'BBR está activado y se conservará después de reiniciar: /etc/sysctl.d/99-hometunnel-bbr.conf'
  bbr_status
}

netflix_check() {
  tmp="$(mktemp)"; trap 'rm -f "$tmp"' RETURN
  curl -fsSL --retry 3 -o "$tmp" 'https://raw.githubusercontent.com/lmc999/RegionRestrictionCheck/main/check.sh'
  echo "SHA-256 descargado de RegionRestrictionCheck: $(sha256sum "$tmp" | awk '{print $1}')"
  bash "$tmp" -E en
}

case "$action" in
  status) bbr_status ;;
  enable-bbr) enable_bbr ;;
  netflix) netflix_check ;;
  *) echo 'Uso: utilities-v6.sh {status|enable-bbr|netflix}' >&2; exit 2 ;;
esac
