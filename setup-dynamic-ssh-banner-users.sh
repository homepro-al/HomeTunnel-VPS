#!/usr/bin/env bash
# Per-user banners on OpenSSH paths: port 22, loopback backend 2222, SlowDNS,
# HCR/HCR-TLS, BHTTP and capacity-fixed tlsmux (all terminate on sshd).
# OpenSSH 9.6 allows `Banner` inside `Match User` and sends it AFTER reading the
# username from SSH_MSG_USERAUTH_REQUEST, so this works on ONE shared port with
# no new ports and no user config/APK changes.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
TS="$(date +%Y%m%d%H%M%S)"
for f in /etc/hometunnel-v6/sshd-backend.conf \
         /etc/ssh/sshd_config.d/99-hometunnel-banner.conf; do
  [[ -f "$f" ]] && cp -a "$f" "${f}.before-htmatch-${TS}"
done

cat > /usr/local/bin/ht-per-user-banner-sync.sh <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
DB=/etc/ssh-limit/user_data_limits.db
[[ -f "$DB" ]] || DB=/etc/ssh-limit/user_limits.db
[[ -f "$DB" ]] || exit 0
CONFS=(/etc/ssh/sshd_config.d/99-hometunnel-banner.conf)
[[ -f /etc/hometunnel-v6/sshd-backend.conf ]] && CONFS+=(/etc/hometunnel-v6/sshd-backend.conf)
START='# >>> HT-PER-USER-BANNER >>>'
END='# <<< HT-PER-USER-BANNER <<<'

block="$START"$'\n'
while IFS=: read -r u _rest; do
  [[ -n "$u" && "$u" != root && "$u" != ubuntu ]] || continue
  [[ -f "/etc/issue.net.$u" ]] || bash /usr/local/bin/ht-user-limits.sh set-banner "$u" >/dev/null 2>&1 || true
  [[ -f "/etc/issue.net.$u" ]] || continue
  block+="Match User $u"$'\n'"    Banner /etc/issue.net.$u"$'\n'
done < "$DB"
block+="$END"

changed=0
for c in "${CONFS[@]}"; do
  cur="$(cat "$c" 2>/dev/null || true)"
  base="$(printf '%s\n' "$cur" | awk -v s="$START" -v e="$END" '
    $0==s {skip=1; next} $0==e {skip=0; next} !skip {print}')"
  candidate="$(printf '%s\n%s\n' "${base%$'\n'}" "$block")"
  if [[ "$cur" != "$candidate" ]]; then
    tmp="$(mktemp)"
    printf '%s\n' "$candidate" > "$tmp"
    if ! /usr/sbin/sshd -t -f "$tmp" 2>/dev/null; then
      echo "sshd -t rejected Match User banner in $c; leaving config unchanged" >&2
      rm -f "$tmp"
      exit 1
    fi
    mv "$tmp" "$c"
    chmod 644 "$c"
    changed=1
  fi
done
[[ "$changed" -eq 1 ]] || exit 0
/usr/sbin/sshd -t 2>/dev/null && systemctl reload ssh 2>/dev/null || :
if [[ -f /etc/hometunnel-v6/sshd-backend.conf ]] && /usr/sbin/sshd -t -f /etc/hometunnel-v6/sshd-backend.conf 2>/dev/null; then
  systemctl restart hometunnel-v6-ssh-backend.service 2>/dev/null || :
fi
EOS
chmod 755 /usr/local/bin/ht-per-user-banner-sync.sh

cat > /etc/systemd/system/ht-per-user-banner-sync.service <<'EOS'
[Unit]
Description=Sync per-user SSH banner Match blocks
[Service]
Type=oneshot
ExecStart=/usr/local/bin/ht-per-user-banner-sync.sh
EOS
cat > /etc/systemd/system/ht-per-user-banner.path <<'EOS'
[Unit]
Description=Watch user DB for per-user SSH banner updates
[Path]
PathChanged=/etc/ssh-limit/user_data_limits.db
Unit=ht-per-user-banner-sync.service
[Install]
WantedBy=multi-user.target
EOS
cat > /etc/systemd/system/ht-per-user-banner-sync.timer <<'EOS'
[Unit]
Description=Periodic per-user SSH banner sync
[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
Unit=ht-per-user-banner-sync.service
[Install]
WantedBy=timers.target
EOS

systemctl daemon-reload
systemctl enable --now ht-per-user-banner.path ht-per-user-banner-sync.timer 2>/dev/null || :
bash /usr/local/bin/ht-per-user-banner-sync.sh || { echo "NOT APPLIED: see error above"; exit 1; }

echo '--- generated Match blocks ---'
grep -A1 '^Match User' /etc/ssh/sshd_config.d/99-hometunnel-banner.conf 2>/dev/null || true
echo '--- live banner self-test on port 22 ---'
u1="$(awk -F: '$1!="" && $1!~/^(root|ubuntu|hometunnel-)/{print $1; exit}' /etc/ssh-limit/user_data_limits.db 2>/dev/null || true)"
u2="$(awk -F: '$1!="" && $1!~/^(root|ubuntu|hometunnel-)/ && $1!="'"$u1"'"{print $1; exit}' /etc/ssh-limit/user_data_limits.db 2>/dev/null || true)"
for u in "$u1" "$u2"; do
  [[ -n "$u" ]] || continue
  out="$(timeout 8 ssh -tt -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o PreferredAuthentications=none -o BatchMode=yes -p 22 "$u@127.0.0.1" 2>&1 || true)"
  if printf '%s' "$out" | grep -q 'HomeTunnel Vpn' && printf '%s' "$out" | grep -q "$u"; then
    echo "OK: port 22 banner for '$u' contains '$u'"
  else
    echo "WARN: port 22 banner check for '$u' did not match" >&2
  fi
done
echo '--- active units ---'
systemctl is-active ht-per-user-banner.path ht-per-user-banner-sync.timer 2>/dev/null || true
