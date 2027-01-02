# Per-user SSH banner (v55)

Every SSH login sees its **own** Username / Device Limit / Speed Limit / Used Data / Quota / Expiry — even when all users connect to the same port at the same time. New users work automatically.

## Files
- `user-limits.sh` — v55: `update_banner()` writes `/etc/issue.net.<user>` for every user; `configure_banner()` preserves custom per-user Banner paths; header `★ HomeTunnel Vpn / Premium Server ★`.
- `patch-dropbear-per-user-banner.sh` — patches Dropbear 2022.83 (`svr-auth.c` + `auth.h`) so `SSH_MSG_USERAUTH_BANNER` is sent **after** the username is read and loads `/etc/issue.net.<username>`. Includes compile-time self-test on port 1499, backup and automatic rollback, plus `ht-banner-refresh.timer` (60s refresh of all users' banner files). Fixes Direct port 143.
- `setup-dynamic-ssh-banner-users.sh` — generates `Match User <u> / Banner /etc/issue.net.<u>` for every user in both OpenSSH configs (port 22 / loopback backend 2222 / SlowDNS / HCR / BHTTP / capacity-fixed tlsmux), with `sshd -t` validation, live self-test and systemd path+timer auto-sync for new users. Fixes all OpenSSH-terminated ports.

## Fresh install order
1. Copy the three scripts to `/root/` and install `user-limits.sh`:
   ```bash
   cp /root/user-limits.sh /usr/local/lib/hometunnel-v6/user-limits.sh
   cp /root/user-limits.sh /usr/local/bin/ht-user-limits.sh
   chmod 755 /usr/local/lib/hometunnel-v6/user-limits.sh /usr/local/bin/ht-user-limits.sh
   ```
2. `bash /root/patch-dropbear-per-user-banner.sh`
3. `bash /root/setup-dynamic-ssh-banner-users.sh`

No new ports, no client config or APK changes are needed. The legacy `/etc/issue.net` (last-auth banner) is now only a fallback.
