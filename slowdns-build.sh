#!/usr/bin/env bash
# Build the production DNSTT engine without replacing the system Go compiler.
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ $EUID -eq 0 ]] || { echo 'run as root' >&2; exit 1; }
case "$(uname -m)" in x86_64|amd64) ;; *) echo 'The default installer supports Linux amd64.' >&2; exit 1;; esac
go_root=/opt/hometunnel-go-1.27.5
build=/var/cache/hometunnel-dnstt/upstream-20260501
if [[ ! -x "$go_root/bin/go" ]] && ! curl -fsIL --connect-timeout 20 -o /dev/null https://go.dev/dl/go1.27.5.linux-amd64.tar.gz; then
  mod="$(go env GOMODCACHE)"
  [[ ! -d "$mod/golang.org" ]] || chmod -R u+w "$mod/golang.org"
  rm -rf "$mod/golang.org/toolchain@v0.0.1-go1.27.5.linux-amd64" "$mod/cache/download/golang.org/toolchain"
  [[ ! -L "$go_root" ]] || rm -f "$go_root"
  if r="$(GOTOOLCHAIN=go1.27.5 go env GOROOT)"; then
    ln -sfn "$r" "$go_root"
  else
    mkdir -p "$go_root/bin"
    ln -sf "$(command -v go)" "$go_root/bin/go"
  fi
fi
if [[ ! -x "$go_root/bin/go" ]]; then
  temp="$(mktemp -d /opt/hometunnel-go-download.XXXXXXXX)"
  trap 'rm -rf -- "$temp"' EXIT
  curl -fL --retry 3 --connect-timeout 20 -o "$temp/go.tar.gz" https://go.dev/dl/go1.27.5.linux-amd64.tar.gz
  printf '%s  %s\n' '174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91' "$temp/go.tar.gz" | sha256sum -c -
  tar -xzf "$temp/go.tar.gz" -C "$temp"
  [[ ! -e "$go_root" ]] || { echo "Incomplete compiler directory: $go_root; inspect before retrying." >&2; exit 1; }
  mv -- "$temp/go" "$go_root"
fi
python3 "$script_dir/dnstt-build.py" --implementation upstream-20260501 \
  --go "$go_root/bin/go" --target linux-amd64 --output "$build"
