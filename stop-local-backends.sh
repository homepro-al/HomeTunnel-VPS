#!/usr/bin/env bash
set -euo pipefail
[[ "${EUID}" -eq 0 ]] || { echo 'Run as root.' >&2; exit 1; }
[[ "${V6_CONFIRM_STOP_BACKENDS:-}" == YES ]] || {
  echo 'Refusing to stop SSH backends without V6_CONFIRM_STOP_BACKENDS=YES.' >&2
  exit 1
}
systemctl stop hometunnel-v6-payloadgate hometunnel-v6-tlsmux hometunnel-v6-sshws hometunnel-v6-dropbear
echo 'v6 loopback backends stopped.'
