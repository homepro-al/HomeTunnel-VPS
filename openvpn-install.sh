#!/usr/bin/env bash
set -euo pipefail

state_dir="${V6_STATE_DIR:-/etc/hometunnel-v6}"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
domain="${V6_DOMAIN:-}"
cert_file="${V6_CERT_FILE:-/etc/certificates/main.crt}"
key_file="${V6_KEY_FILE:-/etc/certificates/main.key}"
die() { echo "v6 OpenVPN: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die 'run as root'
[[ ! -e "$state_dir/openvpn-certificate-service.json" ]] || die 'Mixed authentication is managed; use openvpn-certificates.py instead of overwriting its configuration'
[[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || die 'set V6_DOMAIN'
for command in openvpn python3 node stunnel4; do command -v "$command" >/dev/null || die "missing dependency: $command"; done
[[ -x /usr/share/easy-rsa/easyrsa || -n "$(command -v easyrsa 2>/dev/null || true)" ]] || die 'missing dependency: easy-rsa'
[[ -s "$cert_file" && -s "$key_file" ]] || die 'set V6_CERT_FILE and V6_KEY_FILE to valid TLS files'

install -d -m 700 "$state_dir" /etc/openvpn/easy-rsa /etc/openvpn/server /etc/openvpn/clients
[[ -x /etc/openvpn/easy-rsa/easyrsa ]] || cp -a /usr/share/easy-rsa/. /etc/openvpn/easy-rsa/
if [[ ! -s /etc/openvpn/easy-rsa/pki/ca.crt ]]; then
  (
    cd /etc/openvpn/easy-rsa
    [[ -d pki ]] || ./easyrsa init-pki
    EASYRSA_BATCH=1 EASYRSA_REQ_CN='hometunnel OpenVPN CA' ./easyrsa build-ca nopass
    EASYRSA_BATCH=1 ./easyrsa build-server-full server nopass
    openvpn --genkey secret /etc/openvpn/tls-crypt.key
  )
fi
chmod 600 /etc/openvpn/easy-rsa/pki/private/server.key /etc/openvpn/tls-crypt.key
[[ -f "$state_dir/openvpn-users.json" ]] || printf '[]\n' > "$state_dir/openvpn-users.json"
chmod 600 "$state_dir/openvpn-users.json"

install -m 700 "$script_dir/openvpn-auth-policy.py" /usr/local/libexec/hometunnel-v6-openvpn-password-policy.py
cat > /usr/local/libexec/hometunnel-v6-openvpn-auth <<'EOF'
#!/usr/bin/env bash
exec /usr/local/libexec/hometunnel-v6-openvpn-password-policy.py password-only "$@"
EOF
chmod 700 /usr/local/libexec/hometunnel-v6-openvpn-auth

cat > /etc/openvpn/server/hometunnel-tcp.conf <<'EOF'
local 127.0.0.1
port 11940
proto tcp-server
dev tun-ovpn-tcp
topology subnet
server 10.8.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 1.0.0.1"
ca /etc/openvpn/easy-rsa/pki/ca.crt
cert /etc/openvpn/easy-rsa/pki/issued/server.crt
key /etc/openvpn/easy-rsa/pki/private/server.key
dh none
ecdh-curve prime256v1
data-ciphers AES-256-GCM:AES-128-GCM
script-security 2
auth-user-pass-verify /usr/local/libexec/hometunnel-v6-openvpn-auth via-file
verify-client-cert none
username-as-common-name
# Permit concurrent authenticated devices sharing one ENG account.
duplicate-cn
keepalive 10 60
persist-key
persist-tun
EOF
sed \
  -e 's/^local 127.0.0.1$/port 1194/' \
  -e 's/^port 11940$//' \
  -e 's/^proto tcp-server$/proto udp/' \
  -e 's/^dev tun-ovpn-tcp$/dev tun-ovpn-udp/' \
  -e 's/^server 10\.8\.0\.0 255\.255\.255\.0$/server 10.9.0.0 255.255.255.0/' \
  /etc/openvpn/server/hometunnel-tcp.conf > /etc/openvpn/server/hometunnel-udp.conf
chmod 600 /etc/openvpn/server/hometunnel-*.conf

# TunnelGuard/OpenVPN3 uses one universal TCP profile; its server page supplies
# the per-user credentials and chooses TCP, SSL Direct, or SSL Payload.
cat > /etc/openvpn/client-template.ovpn <<EOF
client
dev tun
proto tcp-client
remote $domain 1194
nobind
persist-key
persist-tun
remote-cert-tls server
auth-user-pass
data-ciphers AES-256-GCM:AES-128-GCM
<ca>
$(cat /etc/openvpn/easy-rsa/pki/ca.crt)
</ca>
<tls-auth>
$(grep -v '^#' /etc/openvpn/tls-crypt.key)
</tls-auth>
key-direction 1
EOF
chmod 600 /etc/openvpn/client-template.ovpn

install -d -m 755 /usr/local/lib/hometunnel-v6
cat > /usr/local/lib/hometunnel-v6/openvpn-tcp-gateway.js <<'EOF'
const net=require('net');
const methods=/^(GET|POST|CONNECT|HEAD|PUT|OPTIONS|PATCH|DELETE|TRACE) /;
const close=s=>{if(s&&!s.destroyed)s.destroy()};
const end=b=>{let n=b.indexOf('\r\n\r\n');return n>=0?n+4:((n=b.indexOf('\n\n'))>=0?n+2:-1)};
const bridge=(c,first)=>{const u=net.connect(11940,'127.0.0.1');let t=setTimeout(()=>close(u),15000);u.once('connect',()=>{clearTimeout(t);if(first.length)u.write(first);c.pipe(u);u.pipe(c)});c.on('error',()=>close(u));c.on('close',()=>close(u));u.on('error',()=>close(c));u.on('close',()=>close(c))};
net.createServer(c=>{c.setNoDelay(true);c.on('error',()=>{});let b=Buffer.alloc(0),done=false,t=setTimeout(()=>close(c),15000),blocks=0;const decide=first=>{if(done)return;done=true;clearTimeout(t);c.removeListener('data',read);bridge(c,first)};const read=d=>{if(done)return;b=Buffer.concat([b,d]);if(b.length>65536)return close(c);while(!done){if(!methods.test(b.toString('latin1',0,Math.min(b.length,16))))return decide(b);const n=end(b);if(n<0)return;if(++blocks>16)return close(c);b=b.subarray(n);if(!b.length)return}};c.on('data',read)}).on('error',()=>{}).listen(1194,'0.0.0.0');
EOF
cat > /usr/local/lib/hometunnel-v6/openvpn-bshield.js <<'EOF'
const net=require('net'),crypto=require('crypto');
const GUID='258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const HTTP=/^(GET|POST|PUT|HEAD|CONNECT|OPTIONS|PATCH|DELETE|TRACE|PROPFIND|MKCOL) /;
const close=s=>{if(s&&!s.destroyed)s.destroy()};
const end=b=>{let n=b.indexOf('\r\n\r\n');return n>=0?n+4:((n=b.indexOf('\n\n'))>=0?n+2:-1)};
net.createServer(c=>{
  c.setNoDelay(true);c.on('error',()=>{});
  let buf=Buffer.alloc(0),up=null,started=false;
  const t0=setTimeout(()=>close(c),20000);
  const attach=first=>{
    if(started||c.destroyed)return;started=true;clearTimeout(t0);c.removeAllListeners('data');
    up=net.connect(11940,'127.0.0.1');
    const t=setTimeout(()=>close(up),15000);
    up.once('connect',()=>{clearTimeout(t);if(first.length)up.write(first);c.pipe(up);up.pipe(c)});
    c.on('error',()=>close(up));c.on('close',()=>close(up));
    up.on('error',()=>close(c));up.on('close',()=>close(c));
  };
  const read=d=>{
    if(started)return;
    buf=Buffer.concat([buf,d]);
    if(buf.length>65536)return close(c);
    if(!HTTP.test(buf.toString('latin1',0,Math.min(buf.length,16))))return attach(buf);
    const n=end(buf);
    if(n<0)return;
    clearTimeout(t0);c.removeListener('data',read);
    const head=buf.toString('latin1',0,n),rest=buf.subarray(n);
    const km=head.match(/sec-websocket-key:\s*([^\r\n]+)/i);
    const accept=km?'Sec-WebSocket-Accept: '+crypto.createHash('sha1').update(km[1].trim()+GUID).digest('base64')+'\r\n':'';
    // Send 101 alone FIRST; wait for the client's first OpenVPN frame before
    // dialing 11940 so the server HARD_RESET can never coalesce with 101.
    c.write('HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'+accept+'\r\n');
    const collect=d2=>{
      buf=Buffer.concat([buf,d2]);
      if(buf.length>65536)return close(c);
      if(buf.length>n)attach(buf.subarray(n));
    };
    c.on('data',collect);
    setTimeout(()=>{if(!started)attach(buf.subarray(n))},3000);
    if(rest.length)attach(rest);
  };
  c.on('data',read);
}).on('error',()=>{}).listen(10081,'127.0.0.1');
EOF
cat > /etc/openvpn/hometunnel-stunnel.conf <<EOF
foreground = yes
pid = /run/hometunnel-openvpn-stunnel.pid
cert = $cert_file
key = $key_file
client = no
syslog = no
debug = 0
output = /dev/null
socket = l:TCP_NODELAY=1
socket = r:TCP_NODELAY=1
TIMEOUTclose = 0
[openvpn]
accept = 0.0.0.0:8433
connect = 127.0.0.1:1194
EOF
chmod 600 /etc/openvpn/hometunnel-stunnel.conf

for type in tcp udp; do
  cat > "/etc/systemd/system/hometunnel-openvpn-$type.service" <<EOF
[Unit]
Description=hometunnel OpenVPN $type
After=network-online.target hometunnel-openvpn-nat.service
Requires=hometunnel-openvpn-nat.service
[Service]
ExecStart=/usr/sbin/openvpn --config /etc/openvpn/server/hometunnel-$type.conf
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
done
cat > /etc/systemd/system/hometunnel-openvpn-gateway.service <<'EOF'
[Unit]
Description=hometunnel OpenVPN public TCP gateway
After=hometunnel-openvpn-tcp.service
Requires=hometunnel-openvpn-tcp.service
[Service]
ExecStart=/usr/bin/node /usr/local/lib/hometunnel-v6/openvpn-tcp-gateway.js
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/hometunnel-openvpn-bshield.service <<'EOF'
[Unit]
Description=hometunnel OpenVPN HTTP upgrade bridge
After=hometunnel-openvpn-tcp.service
Requires=hometunnel-openvpn-tcp.service
[Service]
ExecStart=/usr/bin/node /usr/local/lib/hometunnel-v6/openvpn-bshield.js
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/hometunnel-openvpn-stunnel.service <<'EOF'
[Unit]
Description=hometunnel OpenVPN TLS transport
After=hometunnel-openvpn-gateway.service
Requires=hometunnel-openvpn-gateway.service
[Service]
ExecStart=/usr/bin/stunnel4 /etc/openvpn/hometunnel-stunnel.conf
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/hometunnel-openvpn-nat.service <<'EOF'
[Unit]
Description=hometunnel OpenVPN forwarding and NAT
After=network-online.target
Before=hometunnel-openvpn-tcp.service hometunnel-openvpn-udp.service hometunnel-openvpn-gateway.service
[Service]
Type=oneshot
ExecStart=/usr/local/libexec/hometunnel-v6-openvpn-nat apply
ExecStop=/usr/local/libexec/hometunnel-v6-openvpn-nat remove
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
cat > /usr/local/libexec/hometunnel-v6-openvpn-nat <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
iface="$(ip -4 route show default | awk '/default/ {print $5;exit}')"
case "${1:-}" in
 apply) sysctl -q -w net.ipv4.ip_forward=1; nft delete table ip hometunnel_v6_ovpn 2>/dev/null||true; nft -f - <<EOF_NFT
table ip hometunnel_v6_ovpn {
 chain forward {
  type filter hook forward priority filter; policy accept;
  ip saddr { 10.8.0.0/24, 10.9.0.0/24 } oifname "$iface" accept
  iifname "$iface" ip daddr { 10.8.0.0/24, 10.9.0.0/24 } ct state established,related accept
 }
 chain postrouting {
  type nat hook postrouting priority srcnat; policy accept;
  ip saddr { 10.8.0.0/24, 10.9.0.0/24 } oifname "$iface" masquerade
 }
}
EOF_NFT
 ;;
 remove) nft delete table ip hometunnel_v6_ovpn 2>/dev/null||true;; *) exit 2;; esac
EOF
chmod 700 /usr/local/libexec/hometunnel-v6-openvpn-nat
systemctl daemon-reload
echo 'OpenVPN UDP 1194, TCP 1194, TLS 8433, and /openvpn bridge are installed but not enabled.'
