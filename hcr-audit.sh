#!/usr/bin/env bash
# Read-only HCR diagnostics.
set -uo pipefail
printf '%s\n' '=== HCR service ==='
systemctl status hometunnel-hcr.service hometunnel-hcr-tls.service --no-pager --full || true
printf '%s\n' '=== HCR launch settings ==='
systemctl show hometunnel-hcr.service hometunnel-hcr-tls.service -p ExecStart --no-pager || true
printf '%s\n' '=== HCR and SSH listeners / connections ==='
ss -ltnp | grep -E 'hcr-server|:22[[:space:]]' || true
ss -tnp | grep 'hcr-server' || true
printf '%s\n' '=== Recent HCR logs ==='
journalctl -u hometunnel-hcr.service -u hometunnel-hcr-tls.service -n 60 --no-pager || true
