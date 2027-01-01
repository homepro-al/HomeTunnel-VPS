# Home Tunnel ★ VPS Script

VPS server panel for the **Home Tunnel** app (custom fork). Run as `root` on Debian 12/13 or Ubuntu 22.04/24.04/25.04/25.10. Enter a Cloudflare DNS API token to request a Let's Encrypt certificate, or leave it blank to generate a self-signed one.

> **Before installing:** replace `homepro-al` in `install-hometunnel.sh` and in the link below with your own GitHub account name if you forked this repository, and `TU_CORREO@ejemplo.com` with your ACME contact email.

## Installation

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/homepro-al/HomeTunnel-VPS/main/install-hometunnel.sh)
```

If you downloaded an archive, extract it and run:

```bash
chmod +x *.sh
bash ./install-hometunnel.sh
```

## Protocolos y puertos

| Service | Public ports / path |
|---|---|
| OpenSSH / Dropbear | TCP22 / TCP143 |
| SSH WebSocket | 80, 8080, 8880, 2082, 2086 |
| SSH SSL and SSH WebSocket TLS | 443 |
| Xray VLESS / VMess WS and HTTPUpgrade | 443 TLS |
| Xray VLESS XHTTP | 443 TLS |
| Xray Trojan WebSocket | 443 TLS |
| Xray VLESS REALITY + Vision | 443 TCP |
| Xray VLESS / VMess / Trojan gRPC | 443 TLS, HTTP/2 |
| Shadowsocks 2022 | 8388 TCP |
| OpenVPN WebSocket | 80, 8080, 8880; ruta `/openvpn` |
| OpenVPN TLS | 8433; ruta `/openvpn` |
| OpenVPN | TCP/UDP 1194 |
| UDPx | UDP 1707; requiere perfil y cuenta OpenVPN |
| FastDNS UDP | 5454; requiere perfil y cuenta OpenVPN |
| JTHCP / BHTTP v1 / BHTTP v2 | 90, 8081, 8180 |
| HCR | 8881 NTLS / 8444 TLS |
| DNSTT | UDP 53 |
| VayDNS | UDP 53, DoT 853; usa cuenta y clave DNSTT |
| Slipstream | UDP 53; usa un NS independiente |
| MasterDNS | UDP 53; usa un NS independiente |
| Hysteria 2 | UDP 443 |
| WireGuard | UDP 4000 |
| ZiVPN | UDP 6000-19999 |
| Hysteria 1 | UDP 20000-50000 |
| UDP Custom | UDP 50001-65535 |
| SocksIP | UDP 1195-1706, 1708-3999 |
| ICMP | ICMP Echo |
| BadVPN | 7300 |

Open the menu with the `menu` command.

## SSH User Limits (integrated into menu 01)

Creating an SSH account in **01 → 1** asks for device limit, data quota (GB) and speed limit (Mbps) alongside username, password and validity. These are enforced by background daemons (`user-limits.sh`) that support both Dropbear (`hometunnel-v6-dropbear`) and OpenSSH sessions, and drive a live HTML `/etc/issue.net` banner (enabled for both SSH daemons).

- **01 → 6** edits an existing account's device / data / speed limits.
- **01 → 7** shows the full user status table (online count, used data, quota, remaining, speed, expiry).
- Limits are stored in `/etc/hometunnel-v6/ssh-users.json` and applied to `/etc/ssh-limit/*.db` (compatible with an existing Home VPN Manager setup). The daemons are installed automatically on the first account creation or via `bash /usr/local/bin/ht-user-limits.sh install`.
