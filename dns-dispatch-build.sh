#!/usr/bin/env bash
set -euo pipefail
umask 077
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ $(uname -s) == Linux ]] || { echo 'Build this dispatcher on the target Linux architecture.' >&2; exit 1; }
out="${1:-/var/cache/hometunnel-dns-dispatch}"
mkdir -p "$out"
out="$(cd -- "$out" && pwd)"
cd "$script_dir/dnsdispatch"
go test ./...
CGO_ENABLED=0 go build -trimpath -o "$out/hometunnel-dns-dispatch" .
sha256sum "$out/hometunnel-dns-dispatch" > "$out/hometunnel-dns-dispatch.sha256"
echo "Built $out/hometunnel-dns-dispatch; no listener changed."
