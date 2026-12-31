#!/usr/bin/env bash
set -euo pipefail
restart_bhttp() {
  if [[ -s /etc/hometunnel-v6/bhttp2-state.json ]]; then
    systemctl stop hometunnel-bhttp-mux.service || return 1
    systemctl restart hometunnel-bhttp.service hometunnel-bhttp2.service || return 1
    systemctl start hometunnel-bhttp-mux.service || return 1
    bash "$(dirname -- "${BASH_SOURCE[0]}")/bhttp2-manage.sh" audit || return 1
    echo 'BHTTP v1/v2 shared listeners restarted.'
    return 0
  fi
  systemctl cat hometunnel-bhttp.service >/dev/null 2>&1 || { echo 'BHTTP is not installed.' >&2; return 1; }
  local has_socket=false
  if systemctl cat hometunnel-bhttp-alt.socket >/dev/null 2>&1; then
    has_socket=true
    # The active proxy inherits the listening socket. Stop both together before rebinding.
    systemctl stop hometunnel-bhttp-alt.socket hometunnel-bhttp-alt.service || return 1
    systemctl reset-failed hometunnel-bhttp-alt.socket hometunnel-bhttp-alt.service || true
  fi
  systemctl restart hometunnel-bhttp.service || return 1
  systemctl is-active --quiet hometunnel-bhttp.service || return 1
  if [[ $has_socket == true ]]; then
    systemctl start hometunnel-bhttp-alt.socket || return 1
    systemctl is-active --quiet hometunnel-bhttp-alt.socket || return 1
  fi
  echo 'BHTTP restarted; configured listeners are active.'
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  [[ $EUID -eq 0 ]] || { echo 'Run as root.' >&2; exit 1; }
  if ! restart_bhttp; then
    echo 'BHTTP restart failed. Recent service/socket diagnostics:' >&2
    journalctl -u hometunnel-bhttp -u hometunnel-bhttp-alt.socket -u hometunnel-bhttp-alt.service -n 30 --no-pager >&2 || true
    exit 1
  fi
fi
