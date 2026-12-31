#!/usr/bin/env bash
set -uo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
pick() {
  local choice i
  mapfile -t names < <(python3 "$script_dir/xray-manager.py" list "$protocol" | cut -f1)
  ((${#names[@]})) || { echo 'No accounts found.'; return 1; }
  for i in "${!names[@]}"; do printf '  [%02d] %s\n' "$((i+1))" "${names[$i]}"; done
  echo '  [00] Volver'
  read -r -p 'Selecciona una cuenta: ' choice || return 1
  [[ $choice =~ ^[0-9]{1,3}$ ]] || return 1
  choice=$((10#$choice))
  ((choice>0 && choice<=${#names[@]})) || return 1
  account="${names[$((choice-1))]}"
}
while true; do
  printf '\nADMINISTRAR CUENTAS XRAY\n  [01] VLESS (recomendado)\n  [02] VMess\n  [03] Trojan\n  [04] Shadowsocks 2022\n  [05] Estado\n  [06] Reiniciar Xray\n  [07] Cuentas Xray combinadas (todos los protocolos)\n  [00] Volver\n'
  read -r -p 'Opción: ' option || exit 0
  case "$option" in
    0|00) exit 0;;
    1|01) protocol=vless;; 2|02) protocol=vmess;; 3|03) protocol=trojan;;
    4|04) protocol=shadowsocks;;
    7|07) protocol=combined;;
    5|05) systemctl status hometunnel-xray --no-pager; read -r -p 'Presiona Enter...' _; continue;;
    6|06) systemctl restart hometunnel-xray; read -r -p 'Presiona Enter...' _; continue;;
    *) echo 'Opción no válida.'; continue;;
  esac
  if [[ ! -s "$state_dir/xray-settings.json" ]]; then
    echo 'Instala Xray con: bash /root/eng/xray-install.sh'; continue
  fi
  while true; do
    printf '\nCUENTAS %s\n  [01] Crear\n  [02] Renovar\n  [03] Eliminar\n  [04] Listar\n  [05] Mostrar enlaces de conexión\n  [00] Volver\n' "$protocol"
    read -r -p 'Opción: ' action || exit 0
    case "$action" in
      0|00) break;;
      1|01)
        read -r -p 'Nombre de la cuenta: ' account || exit 0
        read -r -p 'Vigencia (días): ' days || exit 0
        if bash "$script_dir/xray-accounts.sh" create "$protocol" "$account" "$days"; then
          bash "$script_dir/xray-accounts.sh" links "$protocol" "$account"
        fi;;
      2|02) if pick; then read -r -p 'Vigencia (días): ' days || exit 0; bash "$script_dir/xray-accounts.sh" renew "$protocol" "$account" "$days"; fi;;
      3|03) if pick; then
        prompt="¿Eliminar $account? [s/N] "
        if [[ $protocol == combined ]]; then prompt="¿Eliminar $account de los cuatro protocolos Xray? [s/N] "; fi
        read -r -p "$prompt" confirm || exit 0
        [[ $confirm =~ ^[SsYy]$ ]] && bash "$script_dir/xray-accounts.sh" delete "$protocol" "$account"
      fi;;
      4|04) bash "$script_dir/xray-accounts.sh" list "$protocol";;
      5|05) if pick; then bash "$script_dir/xray-accounts.sh" links "$protocol" "$account"; fi;;
      *) echo 'Opción no válida.'; continue;;
    esac
    read -r -p 'Presiona Enter para continuar...' _ || exit 0
  done
done
