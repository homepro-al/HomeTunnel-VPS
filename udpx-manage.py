#!/usr/bin/env python3
"""ENG-managed JotchuaST UDPX/UDPA relay for the existing OpenVPN backend."""
import argparse
import base64
import hashlib
import importlib.util
import ipaddress
import json
import os
import re
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

ROOT=Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('eng_fastdns_checks',ROOT/'fastdns-manage.py')
checks=importlib.util.module_from_spec(spec)
spec.loader.exec_module(checks)
UNIT='hometunnel-udpx.service'
UNIT_FILE=Path('/etc/systemd/system')/UNIT
BASE=Path('/etc/hometunnel-v6')
STATE=BASE/'udpx.json'
SCRIPT=Path('/usr/local/libexec/hometunnel-udpx.py')
KEY=Path('/var/lib/hometunnel-udpx/server.key')
MARKER='# ENG-UDPX-JotchuaST-UDPA\n'
SOURCE=ROOT/'udpx-server-jotchua.py'
SOURCE_COMMIT='c9eaf233b065c2f41dc63d34476b46477d06032e'
SOURCE_SHA256='f990d1efdae4106ffc451212dd6cefa2c6acc77b330320cc777e5eb18194ee4e'


def key_material():
    raw=KEY.read_bytes()
    if raw.lstrip().startswith(b'{'):
        data=json.loads(raw)
        private=base64.b64decode(data['private_key_b64'],validate=True)
        if len(private)!=32:raise ValueError('La clave privada UDPX debe tener 32 bytes')
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
        public=base64.b64encode(X25519PrivateKey.from_private_bytes(private).public_key().public_bytes(
            serialization.Encoding.Raw,serialization.PublicFormat.Raw)).decode()
        if data.get('public_key_b64') not in (None,public):raise ValueError('La clave pública del archivo UDPX no coincide')
        return private,public
    if len(raw)!=32:raise ValueError('Formato de clave privada UDPX desconocido')
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    public=base64.b64encode(X25519PrivateKey.from_private_bytes(raw).public_key().public_bytes(
        serialization.Encoding.Raw,serialization.PublicFormat.Raw)).decode()
    return raw,public


def key_json(private):
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    public=base64.b64encode(X25519PrivateKey.from_private_bytes(private).public_key().public_bytes(
        serialization.Encoding.Raw,serialization.PublicFormat.Raw)).decode()
    return json.dumps({'private_key_b64':base64.b64encode(private).decode(),'public_key_b64':public},indent=2)+'\n'


def unit_text(host,port):
    return MARKER+f'''[Unit]
Description=ENG UDPx/UDPA relay to existing OpenVPN
Requires=hometunnel-openvpn-udp.service
After=network-online.target hometunnel-openvpn-udp.service hometunnel-firewall-migration.service hometunnel-v6-udp-routing.service
[Service]
Type=simple
DynamicUser=yes
LoadCredential=server.key:{KEY}
ExecStart=/usr/bin/python3 {SCRIPT} --listen {host} --port {port} --upstream-host 127.0.0.1 --upstream-port 1194 --key-file ${{CREDENTIALS_DIRECTORY}}/server.key
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
RestrictAddressFamilies=AF_INET
LimitNOFILE=2048
MemoryMax=128M
TasksMax=128
[Install]
WantedBy=multi-user.target
'''


def run(*args,check=True,timeout=30,env=None):
    # Own the subprocess contract: older deployed FastDNS helpers lack env.
    return subprocess.run(list(map(str,args)),capture_output=True,text=True,
                          check=check,timeout=timeout,env=env)


def ownership(data):
    if data.get('owner')!='eng-udpx' or data.get('schema')!=1:
        raise ValueError('Estado UDPX desconocido')
    if not UNIT_FILE.is_file() or UNIT_FILE.is_symlink() or checks.sha(UNIT_FILE)!=data['unitSHA256']:
        raise ValueError('La unidad de UDPX cambió; revísala antes de continuar')
    if not SCRIPT.is_file() or SCRIPT.is_symlink() or checks.sha(SCRIPT)!=data['scriptSHA256']:
        raise ValueError('Falló la comprobación de integridad del relay UDPX')
    return data


def load():
    return ownership(json.loads(STATE.read_text()))


def owns_listener(listen):
    # UDPx1707 is an explicit managed reservation. Do not reuse or relax the
    # FastDNS installer endpoint policy (which intentionally excludes1707).
    host,raw_port=listen.rsplit(':',1)
    address=ipaddress.IPv4Address(host)
    if address.is_unspecified or address.is_multicast or not raw_port.isdecimal():
        raise ValueError('Listener UDPX no válido')
    port=int(raw_port)
    if port!=1707:
        checks.endpoint(listen)
    pid=run('systemctl','show',UNIT,'-p','MainPID','--value').stdout.strip()
    if not pid.isdigit() or int(pid)<=0:return False
    rows=run('ss','-Hlunp','sport = :'+str(port)).stdout.splitlines()
    expected=str(address)+':'+str(port)
    return any(len(row.split())>=4 and row.split()[3]==expected and
               set(re.findall(r'pid=(\d+)',row))=={pid} for row in rows)


def wait_listeners(listeners, timeout=15):
    deadline=time.monotonic()+timeout
    while True:
        if all(owns_listener(listen) for listen in listeners):return
        status=run('systemctl','show',UNIT,'-p','ActiveState','--value').stdout.strip()
        if status=='failed':raise ValueError('UDPX no pudo iniciar; revisa el registro del servicio')
        if time.monotonic()>=deadline:raise ValueError('Se agotó el tiempo de espera del listener UDPX: '+', '.join(listeners))
        time.sleep(.1)


def audit():
    data=load()
    if KEY.is_symlink() or KEY.stat().st_mode & 0o077:
        raise ValueError('Los permisos de la clave privada UDPX no son seguros')
    _,public=key_material()
    if public!=data['publicKey']:
        raise ValueError('La identidad del servidor UDPX no coincide con el estado instalado')
    if data.get('implementationCommit')!=SOURCE_COMMIT or checks.sha(SCRIPT)!=SOURCE_SHA256:
        raise ValueError('La versión fijada de UDPX no coincide; ejecuta install para actualizar')
    checks.backend()
    run('systemctl','is-active','--quiet',UNIT)
    run('systemctl','is-enabled','--quiet',UNIT)
    for listen in data.get('listeners',[data['listen']]):
        if not owns_listener(listen):
            raise ValueError('UDPX no es propietario de su listener UDP')
        checks.network_check(int(listen.rsplit(':',1)[1]))
    print('UDPX '+data['listen']+' ->127.0.0.1:1194/UDP; JotchuaST UDPX/UDPA; listener y backend verificados.')
    print('El inicio de sesión OpenVPN y la navegación requieren una prueba desde la aplicación.')


def details():
    data=load()
    print(json.dumps({'wire':'jotchuast-udpx-udpa','OpenVPNMode':7,
        'UdpxPort':data['port'],'UdpxServerPublicKey':data['publicKey'],
        'UdpxMode':'secure','upstream':'127.0.0.1:1194',
        'compatiblePorts':[int(p.rsplit(':',1)[1]) for p in data.get('listeners',[data['listen']])]},indent=2))


def create_ovpn_profile(account,hwid=None):
    if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_-]{0,31}',account):
        raise ValueError('Nombre de cuenta OpenVPN no válido')
    hwid=hwid or account+'-device-1'
    if not re.fullmatch(r'[A-Za-z0-9_.-]{1,64}',hwid):
        raise ValueError('HWID no válido; usa letras, números, punto, guion o guion bajo')
    data=load()
    accounts=json.loads((BASE/'openvpn-users.json').read_text())
    if not any(item.get('name')==account for item in accounts):
        raise ValueError('No existe esa cuenta OpenVPN')
    source=Path('/etc/openvpn/clients')/(account+'-udp.ovpn')
    if source.is_symlink() or not source.is_file():
        raise ValueError('Falta el perfil UDP normal de esa cuenta; revisa OpenVPN primero')
    lines=source.read_text().splitlines()
    if not any(line.strip()=='proto udp' for line in lines):
        raise ValueError('El perfil base no usa UDP')
    lines=[line for line in lines if not line.startswith('# udpa-')]
    proto_index=next(i for i,line in enumerate(lines) if line.strip()=='proto udp')
    directives=[
        '# udpa-hwid='+hwid,
        '# udpa-mode=secure',
        '# udpa-decoy=dns',
        '# udpa-port='+str(data['port']),
        '# udpa-server-public-key='+data['publicKey'],
    ]
    lines[proto_index+1:proto_index+1]=directives
    destination=source.with_name(account+'-udpx.ovpn')
    checks.atomic(destination,('\n'.join(lines).rstrip()+'\n').encode(),0o600)
    print('Perfil UDPX especial creado: '+str(destination))


def uninstall():
    data=load()
    if data.get('migration1707Backup'):
        raise ValueError('Primero revierte la migración 1707: bash ./udpx-1707.sh rollback '+data['migration1707Backup'])
    backup=Path('/var/backups/hometunnel-v6/udpx')/time.strftime('%Y%m%dT%H%M%SZ',time.gmtime())
    backup.mkdir(parents=True,mode=0o700,exist_ok=False)
    for path in (KEY,SCRIPT,UNIT_FILE,STATE):
        if path.is_symlink():
            raise ValueError('Se rechaza el enlace simbólico: '+str(path))
        shutil.copyfile(path,backup/path.name)
        (backup/path.name).chmod(0o600)
    run('systemctl','disable','--now',UNIT)
    for path in (SCRIPT,UNIT_FILE,STATE):
        path.unlink()
    # Keep the identity protected on disk so reinstall cannot silently rotate it.
    run('systemctl','daemon-reload')
    print('UDPX desinstalado; se conservó la identidad en '+str(KEY)+'; respaldo: '+str(backup))


def upgrade_existing(data):
    if checks.sha(SOURCE)!=SOURCE_SHA256:raise ValueError('La suma de verificación del servidor UDPX de JotchuaST no coincide')
    private,public=key_material()
    if public!=data['publicKey']:raise ValueError('La identidad UDPX existente no coincide con su estado')
    host=data['listen'].rsplit(':',1)[0]
    listeners=data.get('listeners',[data['listen']])
    port=1707 if 1707 in [int(item.rsplit(':',1)[1]) for item in listeners] else data['port']
    new_listen=host+':'+str(port)
    marker=BASE/'udpx-1707-reservation.json'
    if marker.is_file():
        reservation=json.loads(marker.read_text())
        if reservation.get('phase')!='active':raise ValueError('La migración UDPX 1707 está incompleta; reviértela antes de actualizar')
    if port==1707 and not marker.is_file():
        raise ValueError('Falta la reserva UDPX 1707; ejecuta primero la migración administrada')
    backup=Path('/var/backups/hometunnel-v6/udpx')/('upstream-'+time.strftime('%Y%m%dT%H%M%SZ',time.gmtime()))
    backup.mkdir(parents=True,mode=0o700,exist_ok=False)
    files=(KEY,SCRIPT,UNIT_FILE,STATE)
    for index,path in enumerate(files):
        if path.is_symlink() or not path.is_file():raise ValueError('Archivo administrado inexistente o inseguro: '+str(path))
        checks.atomic(backup/str(index),path.read_bytes(),0o600)
    checks.atomic(backup/'manifest.json',json.dumps({'files':[str(p) for p in files],'publicKey':public},indent=2).encode(),0o600)
    upgraded=dict(data,implementationCommit=SOURCE_COMMIT,listen=new_listen,port=port,listeners=[new_listen],
                  scriptSHA256=SOURCE_SHA256,unitSHA256='')
    checks.backend()
    run('systemctl','stop',UNIT)
    try:
        checks.atomic(KEY,key_json(private).encode(),0o600)
        checks.atomic(SCRIPT,SOURCE.read_bytes(),0o644)
        checks.atomic(UNIT_FILE,unit_text(host,port).encode(),0o644)
        upgraded['unitSHA256']=checks.sha(UNIT_FILE)
        checks.atomic(STATE,json.dumps(upgraded,indent=2).encode(),0o600)
        run('systemctl','daemon-reload');run('systemctl','start',UNIT)
        wait_listeners(upgraded['listeners'])
        audit()
    except BaseException as original:
        try:
            run('systemctl','stop',UNIT,check=False)
            for index,path in enumerate(files):checks.atomic(path,(backup/str(index)).read_bytes(),0o600 if path in (KEY,STATE) else 0o644)
            run('systemctl','daemon-reload');run('systemctl','start',UNIT)
            wait_listeners(data.get('listeners',[data['listen']]))
        except BaseException as recovery:
            raise ValueError('Falló la actualización UDPX: '+str(original)+'; también falló la reversión: '+str(recovery)+'; respaldo: '+str(backup)) from original
        raise
    print('UDPX se actualizó a JotchuaST UDPX/UDPA. Se conservó la identidad X25519 del servidor. Respaldo: '+str(backup))


def install(args):
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    if STATE.exists():
        data=load()
        if args.listen:
            requested_host,requested_port=args.listen.rsplit(':',1)
            if requested_host!=data['listen'].rsplit(':',1)[0] or requested_port not in ('1707','5455'):
                raise ValueError('El listener existente es distinto; se cancela el reemplazo')
        if data.get('implementationCommit')==SOURCE_COMMIT and checks.sha(SCRIPT)==SOURCE_SHA256:
            audit()
        else:
            upgrade_existing(data)
        return
    if UNIT_FILE.exists() or SCRIPT.exists() or KEY.exists():
        raise ValueError('Hay archivos UDPX sin administrar; revísalos antes de instalar')
    # A legacy bootstrap is immediately converted by the public install CLI.
    requested=args.listen or checks.default_listener().rsplit(':',1)[0]+':1707'
    host,requested_port=requested.rsplit(':',1)
    if requested_port not in ('1707','5455'):raise ValueError('El puerto público UDPX es 1707; migra el puerto heredado 5455 con activate')
    listen=host+':5455'
    host,port=checks.endpoint(listen)
    checks.backend()
    if run('ss','-Hlunp','sport = :'+str(port)).stdout.strip():
        raise ValueError('El puerto UDP ya está ocupado')
    checks.network_check(port)
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as probe:
        probe.bind((host,port))
    key=X25519PrivateKey.generate()
    raw=key.private_bytes(serialization.Encoding.Raw,serialization.PrivateFormat.Raw,serialization.NoEncryption())
    pub=base64.b64encode(key.public_key().public_bytes(serialization.Encoding.Raw,serialization.PublicFormat.Raw)).decode()
    if checks.sha(SOURCE)!=SOURCE_SHA256:raise ValueError('La suma de verificación del servidor UDPX de JotchuaST no coincide')
    unit=unit_text(host,port)
    created=[]
    try:
        KEY.parent.mkdir(parents=True,mode=0o700)
        for path,data,mode in ((KEY,key_json(raw).encode(),0o600),(SCRIPT,SOURCE.read_bytes(),0o644),(UNIT_FILE,unit.encode(),0o644)):
            checks.atomic(path,data,mode);created.append(path)
        record={'schema':1,'owner':'eng-udpx','implementationCommit':SOURCE_COMMIT,'listen':listen,'port':port,'publicKey':pub,
                'scriptSHA256':checks.sha(SCRIPT),'unitSHA256':checks.sha(UNIT_FILE)}
        checks.atomic(STATE,json.dumps(record).encode());created.append(STATE)
        run('systemctl','daemon-reload')
        run('systemctl','enable','--now',UNIT)
        for _ in range(30):
            if checks.owns(UNIT,listen):break
            time.sleep(.1)
        audit()
    except Exception:
        run('systemctl','disable','--now',UNIT,check=False)
        for path in reversed(created):
            path.unlink(missing_ok=True)
        run('systemctl','daemon-reload',check=False)
        raise


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=('install','audit','details','profile','uninstall'))
    parser.add_argument('account',nargs='?')
    parser.add_argument('hwid',nargs='?')
    parser.add_argument('--listen')
    args=parser.parse_args()
    if args.action=='profile' and not args.account:
        parser.error('profile requiere el nombre de una cuenta OpenVPN')
    if sys.platform!='linux' or os.geteuid()!=0:
        raise ValueError('Ejecuta como root en Linux')
    os.umask(0o077)
    import fcntl
    with open('/run/lock/hometunnel-udpx.lock','w') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        if args.action=='install':install(args)
        elif args.action=='audit':audit()
        elif args.action=='profile':create_ovpn_profile(args.account,args.hwid)
        elif args.action=='uninstall':uninstall()
        else:details()
    if args.action=='install':
        # Release this lock before the transactional migration acquires it.
        result=run('bash',ROOT/'udpx-1707.sh','activate',timeout=180,check=False)
        print(result.stdout,end='')
        if result.returncode:
            raise ValueError('Falló la activación de UDPX 1707; revisa el informe de reversión: '+result.stderr.strip())
        details()


if __name__=='__main__':
    try:main()
    except ImportError:
        raise SystemExit('UDPX: instala primero python3-cryptography de Debian: apt-get install python3-cryptography')
    except (ValueError,OSError,subprocess.SubprocessError) as error:
        raise SystemExit('UDPX: '+str(error))
