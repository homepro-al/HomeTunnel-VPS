#!/usr/bin/env bash
# TRUE per-user SSH banner on ONE shared port — no new ports, no user config or APK changes.
# Dropbear 2022.83 sends SSH_MSG_USERAUTH_BANNER in recv_msg_userauth_request() just
# BEFORE reading `username` from that very same packet. Patch moves the send to
# AFTER username is read and loads /etc/issue.net.<username> (maintained live by
# user-limits.sh). Every user sees their own stats, even simultaneously.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
TS="$(date +%Y%m%d%H%M%S)"
DB=/etc/ssh-limit/user_data_limits.db
[[ -f "$DB" ]] || DB=/etc/ssh-limit/user_limits.db

DROPBEAR_BIN="$(command -v dropbear || echo /usr/sbin/dropbear)"
[[ -x "$DROPBEAR_BIN" ]] || { echo "dropbear not found" >&2; exit 1; }
VER="$( "$DROPBEAR_BIN" -V 2>&1 | grep -oE '[0-9]{4}\.[0-9]+' | head -n1 || true )"
[[ -n "$VER" ]] || { echo "cannot detect dropbear version" >&2; exit 1; }
echo "Installed Dropbear: $VER (bin: $DROPBEAR_BIN)"

if ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq build-essential zlib1g-dev
fi

BUILD=/tmp/ht-dropbear-peruser-$$
mkdir -p "$BUILD"
cd "$BUILD"
echo "Downloading Dropbear source $VER ..."
curl -fsSL "https://github.com/mkj/dropbear/archive/refs/tags/DROPBEAR_${VER}.tar.gz" -o src.tar.gz
tar -xzf src.tar.gz
cd "dropbear-DROPBEAR_${VER}"

python3 - <<'PY'
from pathlib import Path
p = Path('svr-auth.c')
s = p.read_text()
helper = r'''/* Per-user banner: username is known before auth finishes; load its own file */
static void send_per_user_banner(const char *username) {
	buffer *banner = NULL;
	char path[512];
	struct stat st;
	FILE *f;
	size_t n, i;
	unsigned int len;

	if (ses.authstate.banner_sent) {
		return;
	}
	ses.authstate.banner_sent = 1;

	if (username && *username) {
		for (i = 0; username[i]; ++i) {
			char c = username[i];
			if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
			      (c >= '0' && c <= '9') || c == '_' || c == '-')) {
				username = NULL;
				break;
			}
		}
		if (username && strlen(username) < sizeof(path) - 32) {
			snprintf(path, sizeof(path), "/etc/issue.net.%s", username);
			if (stat(path, &st) == 0 && S_ISREG(st.st_mode) &&
			    st.st_size > 0 && st.st_size < 65536) {
				f = fopen(path, "rb");
				if (f) {
					len = (unsigned int)st.st_size;
					banner = buf_new(len + 1);
					n = fread(buf_getwriteptr(banner, len), 1, len, f);
					fclose(f);
					if (n > 0) {
						buf_incrwritepos(banner, (unsigned int)n);
						send_msg_userauth_banner(banner);
						buf_free(banner);
						return;
					}
					buf_free(banner);
				}
			}
		}
	}
	if (svr_opts.banner) {
		send_msg_userauth_banner(svr_opts.banner);
		buf_free(svr_opts.banner);
		svr_opts.banner = NULL;
	}
}

'''
anchor = '/* handle a userauth request, check validity, pass to password or pubkey'
assert anchor in s, 'svr-auth.c layout changed'
s = s.replace('#include "dbrandom.h"', '#include "dbrandom.h"\n#include <sys/stat.h>', 1)
s = s.replace(anchor, helper + anchor, 1)
ah = Path('auth.h')
ahs = ah.read_text()
assert '\tunsigned int perm_warn;' in ahs, 'auth.h layout changed'
ahs = ahs.replace('\tunsigned int perm_warn;', '\tunsigned int banner_sent; /* per-user banner already sent for this session */\n\tunsigned int perm_warn;', 1)
ah.write_text(ahs)
old = ("\t/* send the banner if it exists, it will only exist once */\n"
       "\tif (svr_opts.banner) {\n"
       "\t\tsend_msg_userauth_banner(svr_opts.banner);\n"
       "\t\tbuf_free(svr_opts.banner);\n"
       "\t\tsvr_opts.banner = NULL;\n"
       "\t}\n\n"
       "\tusername = buf_getstring(ses.payload, &userlen);\n"
       "\tservicename = buf_getstring(ses.payload, &servicelen);\n"
       "\tmethodname = buf_getstring(ses.payload, &methodlen);\n")
new = ("\tusername = buf_getstring(ses.payload, &userlen);\n"
       "\tservicename = buf_getstring(ses.payload, &servicelen);\n"
       "\tmethodname = buf_getstring(ses.payload, &methodlen);\n\n"
       "\t/* Per-user banner: username is now known, before authentication completes */\n"
       "\tsend_per_user_banner(username);\n")
assert old in s, 'banner block not found (unexpected dropbear version)'
s = s.replace(old, new, 1)
p.write_text(s)
print('svr-auth.c patched')
PY

./configure --prefix=/usr --sysconfdir=/etc --localstatedir=/var >/dev/null
make -j"$(nproc)" PROGRAMS=dropbear >/dev/null
NEW_BIN="$PWD/dropbear"
"$NEW_BIN" -V

# Quick smoke test on a temporary port before touching the live binary.
"$NEW_BIN" -F -E -p 0.0.0.0:1499 -b /etc/issue.net >/tmp/ht-db-test.log 2>&1 &
TEST_PID=$!
sleep 1
if ! kill -0 "$TEST_PID" 2>/dev/null; then
  cat /tmp/ht-db-test.log >&2
  echo "patched dropbear failed smoke test; live binary unchanged" >&2
  exit 1
fi
SSHOUT="$(timeout 8 ssh -tt -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o PreferredAuthentications=none -o BatchMode=yes -p 1499 aunglay@127.0.0.1 2>&1 || true)"
kill "$TEST_PID" 2>/dev/null || :
wait "$TEST_PID" 2>/dev/null || :
if grep -q 'Bad buf_' /tmp/ht-db-test.log || ! printf '%s' "$SSHOUT" | grep -q 'HomeTunnel Vpn'; then
  echo "banner self-test failed; live binary unchanged" >&2
  tail -n 10 /tmp/ht-db-test.log >&2
  exit 1
fi
echo "Banner self-test OK (aunglay's banner received on port 1499)"

# Ensure every user has a fresh per-user banner file.
if [[ -f "$DB" ]]; then
  while IFS=: read -r u _rest; do
    [[ -n "$u" && "$u" != root && "$u" != ubuntu ]] || continue
    bash /usr/local/bin/ht-user-limits.sh set-banner "$u" >/dev/null 2>&1 || :
  done < "$DB"
fi

# Keep a 60-second all-user banner refresh so data counters of all users stay fresh.
cat > /usr/local/bin/ht-banner-refresh.sh <<'EOS'
#!/usr/bin/env bash
DB=/etc/ssh-limit/user_data_limits.db
[[ -f "$DB" ]] || DB=/etc/ssh-limit/user_limits.db
[[ -f "$DB" ]] || exit 0
while IFS=: read -r u _rest; do
  [[ -n "$u" && "$u" != root && "$u" != ubuntu ]] || continue
  bash /usr/local/bin/ht-user-limits.sh set-banner "$u" </dev/null >/dev/null 2>&1 || :
done < "$DB"
EOS
chmod 755 /usr/local/bin/ht-banner-refresh.sh
cat > /etc/systemd/system/ht-banner-refresh.service <<'EOS'
[Unit]
Description=Refresh per-user SSH banner files
[Service]
Type=oneshot
ExecStart=/usr/local/bin/ht-banner-refresh.sh
EOS
cat > /etc/systemd/system/ht-banner-refresh.timer <<'EOS'
[Unit]
Description=Refresh per-user SSH banner files every minute
[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
Unit=ht-banner-refresh.service
[Install]
WantedBy=timers.target
EOS
systemctl daemon-reload
systemctl enable --now ht-banner-refresh.timer

# Swap binary with automatic rollback if dropbear fails to restart.
cp -a "$DROPBEAR_BIN" "${DROPBEAR_BIN}.before-peruser-${TS}"
install -m 755 "$NEW_BIN" "$DROPBEAR_BIN"
if ! systemctl restart hometunnel-v6-dropbear.service; then
  cp -a "${DROPBEAR_BIN}.before-peruser-${TS}" "$DROPBEAR_BIN"
  systemctl restart hometunnel-v6-dropbear.service || :
  echo "ROLLBACK: restored original dropbear" >&2
  exit 1
fi
rm -rf "$BUILD"

echo '--- active dropbear ---'
systemctl is-active hometunnel-v6-dropbear.service
"$DROPBEAR_BIN" -V
echo '--- per-user banners ---'
grep -H 'Username' /etc/issue.net.* 2>/dev/null || true
echo '--- timer ---'
systemctl is-active ht-banner-refresh.timer
