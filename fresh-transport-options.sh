#!/usr/bin/env bash
# Sourced by the fresh installer. Skipping a transport never stops/removes one.
detected_vps_ipv4() {
  local address
  address="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") {print $(i+1); exit}}')" || address=''
  if [[ -z $address ]]; then
    address="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR==1 {split($4,a,"/"); print a[1]}')" || address=''
  fi
  [[ -n $address ]] || { echo 'No se detectó la IPv4 de este VPS; revisa la configuración de red local.' >&2; return 1; }
  printf '%s' "$address"
}

icmp_setup_address() {
  local state="$1"
  if [[ -s "$state/icmp.json" ]]; then
    # Never silently change the address of an existing ICMP installation.
    python3 -c 'import ipaddress,json,sys; print(ipaddress.IPv4Address(json.load(open(sys.argv[1]))["listen"]))' "$state/icmp.json"
  else
    detected_vps_ipv4
  fi
}

fresh_transport_choice() {
  local label="$1" default="$2" answer
  while true; do
    read -r -p "$label [$([[ $default == 1 ]] && printf 'S/n' || printf 's/N')]: " answer || return 1
    case "${answer,,}" in
      '') printf '%s' "$default"; return ;;
      y|yes|s|si|sí) printf '1'; return ;;
      n|no) printf '0'; return ;;
      *) echo 'Responde sí o no.' >&2 ;;
    esac
  done
}

fresh_transport_choices() {
  install_slipstream="$(fresh_transport_choice '¿Instalar Slipstream?' "${V6_INSTALL_SLIPSTREAM:-1}")" || return
  install_masterdns="$(fresh_transport_choice '¿Instalar MasterDNS?' "${V6_INSTALL_MASTERDNS:-0}")" || return
  if [[ $install_masterdns == 1 && $install_slipstream == 0 ]]; then
    echo 'MasterDNS requiere actualmente el despachador compartido de DNSTT/Slipstream.' >&2
    if [[ $(fresh_transport_choice '¿Instalar también Slipstream para usar MasterDNS?' 0) == 1 ]]; then
      install_slipstream=1
    else
      install_masterdns=0
      echo 'Se omitió MasterDNS. DNSTT/VayDNS seguirán habilitados.' >&2
    fi
  fi
  install_icmp="$(fresh_transport_choice '¿Instalar ICMP + SSH?' "${V6_INSTALL_ICMP:-0}")" || return
}

fresh_transport_apply() {
  if [[ $install_slipstream == 1 ]]; then
    bash "$script_dir/offer-slipstream.sh" "$domain" "$slowdns_ns" "$slipstream_ns" || return
  else
    echo 'Se omitió Slipstream; se conservan los servicios e identidades existentes.'
  fi
  if [[ $install_masterdns == 1 ]]; then
    bash "$script_dir/masterdns-manage.sh" install --domain "$masterdns_ns" || return
  else
    echo 'Se omitió MasterDNS; se conservan los servicios e identidades existentes.'
  fi
  if [[ $install_icmp == 1 ]]; then
    bash "$script_dir/icmp-manage.sh" install --listen "$icmp_ip" || return
  else
    echo 'Se omitió ICMP; se conservan los servicios e identidades existentes.'
  fi
}

fresh_transport_units() {
  if [[ $install_slipstream == 1 ]]; then printf '%s\n' hometunnel-slipstream hometunnel-dns-dispatch; fi
  if [[ $install_masterdns == 1 ]]; then printf '%s\n' hometunnel-masterdns; fi
  if [[ $install_icmp == 1 ]]; then printf '%s\n' hometunnel-icmp; fi
  return 0
}
