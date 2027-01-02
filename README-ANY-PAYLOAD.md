# OpenVPN "any payload" support (v55.2)

Fresh installs (`install-hometunnel.sh`) automatically install this. Existing
servers can apply it manually with:

```bash
bash /root/fix-ovpn-all-payloads.sh
```

## What it changes

- `openvpn-install.sh` installs a tolerant `/openvpn` bridge on `127.0.0.1:10081`
  (`hometunnel-openvpn-bshield.service`). It accepts any HTTP method/path/headers
  (or raw OpenVPN bytes), replies `101 Switching Protocols`, and waits for the
  client's first OpenVPN frame before connecting to `127.0.0.1:11940`.
- `fix-ovpn-all-payloads.sh` installs `any-payload-dispatcher.js` on
  `127.0.0.1:3102` (`hometunnel-any-payload-dispatcher.service`) and a
  high-priority drop-in `99-anypayload.conf` that moves `hometunnel-v6-payloadgate`
  from `127.0.0.1:3102` to `127.0.0.1:3104`, preserving all managed overrides
  (notably `80-hometunnel-ssh-backend.conf`).
- The dispatcher sends `101` immediately for HTTP-like payloads, then scans the
  byte stream for a valid OpenVPN `P_CONTROL_HARD_RESET_CLIENT` frame
  (2-byte length 6..4096 + opcode `0x38`/`0x30`):
  - OpenVPN frame → `127.0.0.1:11940`
  - anything else (SSH / WebSocket / other payloads) → `127.0.0.1:3104`
    with fallback to `127.0.0.1:143` if 3104 refuses.

Routes: nginx `/openvpn` → `10081`, all other HTTP/WS paths → `3102`;
HAProxy plain 80/8080/8880 and TLS 443 → `3102` (with `/openvpn` → `10081`
on the nginx layer). Direct OpenVPN on 1194 and the mobile app's SSH Direct
are unchanged.

## Verification

```bash
systemctl is-active hometunnel-any-payload-dispatcher hometunnel-v6-payloadgate hometunnel-openvpn-bshield
ss -lntp | grep -E ':(3102|3104|10081|11940)'
tail -n 10 /var/log/ht-anypay.log
```

## Rollback

The installer prints a rollback command with a timestamped unit backup, e.g.:

```bash
systemctl stop hometunnel-any-payload-dispatcher.service
rm -f /etc/systemd/system/hometunnel-v6-payloadgate.service.d/99-anypayload.conf
cp -a /etc/systemd/system/hometunnel-v6-payloadgate.service.before-anypayload-YYYYMMDDHHMMSS /etc/systemd/system/hometunnel-v6-payloadgate.service
systemctl daemon-reload
systemctl restart hometunnel-v6-payloadgate.service
```
