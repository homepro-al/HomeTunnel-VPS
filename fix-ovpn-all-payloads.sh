#!/usr/bin/env bash
# HomeTunnel v55.2: fresh-install integration. Idempotent, safe to re-run.
# Make OVPN Proxy+Payload work with ANY payload (any method/path/Host, even
# malformed payloads with mid-header blank lines), while keeping SSH/custom
# WebSocket payloads working. Puts a byte-sniffing dispatcher at 127.0.0.1:3102
# in front of the existing payloadgate (moved to 127.0.0.1:3104 via a
# high-priority systemd drop-in so existing managed overrides don't win):
#   OpenVPN HARD_RESET_CLIENT frame anywhere in the stream -> 127.0.0.1:11940
#   anything else                                          -> 127.0.0.1:3104
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
TS="$(date +%Y%m%d%H%M%S)"
UNIT=/etc/systemd/system/hometunnel-v6-payloadgate.service
DROPIN=/etc/systemd/system/hometunnel-v6-payloadgate.service.d/99-anypayload.conf
JS=/usr/local/lib/hometunnel-v6/any-payload-dispatcher.js
DUNIT=/etc/systemd/system/hometunnel-any-payload-dispatcher.service
NODE_BIN="$(command -v node || true)"
[[ -n "$NODE_BIN" ]] || { echo "node not found" >&2; exit 1; }
[[ -f "$UNIT" ]] || { echo "$UNIT not found" >&2; exit 1; }

# Undo the earlier in-place sed edit if present; we use a drop-in instead.
LAST_BAK="$(ls -1t "${UNIT}".before-anypayload-* 2>/dev/null | head -n1 || true)"
if [[ -n "$LAST_BAK" ]] && grep -q -- '-listen 127.0.0.1:3104' "$UNIT"; then
  cp -a "$LAST_BAK" "$UNIT"
fi
cp -a "$UNIT" "${UNIT}.before-anypayload-${TS}"
rm -f "$DROPIN"
systemctl daemon-reload

ORIG_EXEC="$( { cat "$UNIT"; for f in $(ls -1 /etc/systemd/system/hometunnel-v6-payloadgate.service.d/*.conf 2>/dev/null | grep -v '/99-anypayload.conf$'); do printf '[Service]\n'; cat "$f"; done; } | awk '/^\[/ {sec=$0} sec=="[Service]" && /^ExecStart=/ {line=$0} END {print line}' | sed 's/^ExecStart=//' )"
NEW_EXEC="${ORIG_EXEC//-listen 127.0.0.1:3102/-listen 127.0.0.1:3104}"
[[ -n "$ORIG_EXEC" && "$ORIG_EXEC" != "$NEW_EXEC" ]] || { echo "could not resolve plain payloadgate ExecStart with -listen 127.0.0.1:3102: $ORIG_EXEC" >&2; exit 1; }

cat > "$JS" <<'EOF'
const net=require('net'),fs=require('fs');
const LOG='/var/log/ht-anypay.log';
const log=(...a)=>{try{fs.appendFileSync(LOG,new Date().toISOString().slice(11,23)+' '+a.join(' ')+'\n')}catch(e){}};
const HTTP=/^(GET|POST|PUT|HEAD|CONNECT|OPTIONS|PATCH|DELETE|TRACE|PROPFIND|MKCOL) /;
const close=s=>{if(s&&!s.destroyed)s.destroy()};
// Look for an OpenVPN P_CONTROL_HARD_RESET_CLIENT frame (2-byte length + 0x38/0x30)
// ANYWHERE in the byte stream, so arbitrary/malformed HTTP payloads don't matter.
const findOvpn=b=>{
  const max=Math.min(b.length-4,8192);
  for(let i=0;i<=max;i++){
    const len=(b[i]<<8)|b[i+1];
    if(len<6||len>4096||i+2+len>b.length)continue;
    if(b[i+2]===0x38||b[i+2]===0x30)return i;
  }
  return -1;
};
let seq=0;
net.createServer(c=>{
  const id=++seq;
  c.setNoDelay(true);c.on('error',()=>{});
  let buf=Buffer.alloc(0),started=false,sent101=false;
  const t0=setTimeout(()=>{log(id,'timeout');close(c)},20000);
  const pipePair=(u,suppressHttp)=>{
    let hb=Buffer.alloc(0),suppress=suppressHttp;
    u.on('data',d=>{
      if(suppress){
        hb=Buffer.concat([hb,d]);
        if(hb.length>=5&&hb.toString('latin1',0,5)!=='HTTP/'){
          suppress=false;c.write(hb);hb=Buffer.alloc(0);return;
        }
        let m=hb.indexOf('\r\n\r\n');
        if(m>=0)m+=4;
        else{const k=hb.indexOf('\n\n');m=k<0?-1:k+2}
        if(m<0){if(hb.length>256){suppress=false;c.write(hb);hb=Buffer.alloc(0)}return}
        suppress=false;
        const rest=hb.subarray(m);
        if(rest.length)c.write(rest);
        hb=Buffer.alloc(0);
        return;
      }
      c.write(d);
    });
    c.pipe(u);
    u.on('error',()=>close(c));u.on('close',()=>close(c));
    c.on('error',()=>close(u));c.on('close',()=>close(u));
  };
  const connect=(port,data,label,suppress)=>{
    if(started||c.destroyed)return;
    started=true;clearTimeout(t0);c.removeAllListeners('data');
    log(id,label,'len='+data.length+' first='+data.subarray(0,8).toString('hex'));
    const u=net.connect(port,'127.0.0.1');
    let t=setTimeout(()=>close(u),15000);
    u.once('connect',()=>{clearTimeout(t);if(data.length)u.write(data);pipePair(u,suppress)});
    u.on('error',()=>{
      clearTimeout(t);
      if(port===3104&&!c.destroyed){
        const f=net.connect(143,'127.0.0.1');
        let t2=setTimeout(()=>close(f),15000);
        f.once('connect',()=>{clearTimeout(t2);const s=buf.indexOf(Buffer.from('SSH-2.0-'));if(s>=0)f.write(buf.subarray(s));pipePair(f,false)});
        f.on('error',()=>{clearTimeout(t2);close(c)});
      }else close(c);
    });
  };
  c.on('data',d=>{
    if(started)return;
    buf=Buffer.concat([buf,d]);
    if(buf.length>131072){log(id,'overflow');return close(c)}
    if(!sent101){
      if(HTTP.test(buf.toString('latin1',0,Math.min(buf.length,16)))){
        sent101=true;clearTimeout(t0);
        c.write('HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n');
        log(id,'http',buf.toString('latin1').split('\r\n')[0]);
        setTimeout(()=>{if(!started)connect(3104,buf,'ssh-timeout',true)},2000);
      }else{
        connect(3104,buf,'raw',false);
      }
    }
    if(!started&&sent101){
      const k=findOvpn(buf);
      if(k>=0)return connect(11940,buf.subarray(k),'ovpn',false);
      if(buf.includes(Buffer.from('SSH-2.0-')))return connect(3104,buf,'ssh',true);
    }
  });
}).on('error',()=>{}).listen(3102,'127.0.0.1');
EOF
node --check "$JS"

cat > "$DUNIT" <<EOF
[Unit]
Description=HomeTunnel any-payload protocol dispatcher
After=network.target hometunnel-v6-payloadgate.service

[Service]
ExecStart=$NODE_BIN $JS
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

mkdir -p "$(dirname "$DROPIN")"
cat > "$DROPIN" <<EOF
[Service]
ExecStart=
ExecStart=$NEW_EXEC
EOF

systemctl daemon-reload
systemctl restart hometunnel-v6-payloadgate.service
systemctl enable hometunnel-any-payload-dispatcher.service
systemctl restart hometunnel-any-payload-dispatcher.service
sleep 1
systemctl is-active hometunnel-v6-payloadgate.service hometunnel-any-payload-dispatcher.service || {
  echo '--- dispatcher failure log ---'
  journalctl -u hometunnel-any-payload-dispatcher -n 15 --no-pager
  exit 1
}
ss -lntp | grep -E ':(3102|3104|10081|11940)'

echo '--- self-test: arbitrary path + OpenVPN first frame on port 3102 ---'
node - <<'JS'
const net=require('net');
const c=net.connect(3102,'127.0.0.1');
let got=Buffer.alloc(0),sent=false;
c.setTimeout(5000);
c.on('connect',()=>c.write('PUT wss://ftp.mectel.com.mm/ HTTP/1.1\r\nHost: ftp.mectel.com.mm\r\nUpgrade: websocket\r\n\r\n'));
c.on('data',d=>{
  got=Buffer.concat([got,d]);
  if(!sent&&got.toString('latin1').includes('\r\n\r\n')){
    sent=true;
    console.log(got.toString('latin1').split('\r\n')[0]);
    const frame=Buffer.alloc(34);frame[1]=32;frame[2]=0x38;frame[3]=0x07;
    c.write(frame);
  }
});
c.on('timeout',()=>{console.log('TIMEOUT');c.destroy()});
c.on('error',e=>{console.log('ERR',e.code)});
setTimeout(()=>c.destroy(),1200);
JS
sleep 1
echo '--- dispatcher decisions ---'
tail -n 10 /var/log/ht-anypay.log
echo '--- rollback (if needed) ---'
echo "systemctl stop hometunnel-any-payload-dispatcher.service; rm -f $DROPIN; cp -a ${UNIT}.before-anypayload-${TS} $UNIT; systemctl daemon-reload; systemctl restart hometunnel-v6-payloadgate.service"
