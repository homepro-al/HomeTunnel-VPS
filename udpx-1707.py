#!/usr/bin/env python3
"""Owned migration to UDPx1707 only, retaining the existing relay identity."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('udpx_manager', ROOT/'udpx-manage.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
MARKER = m.BASE/'udpx-1707-reservation.json'
HELPER = Path('/usr/local/libexec/hometunnel-v6-udp-routing')
ROUTES = m.BASE/'routes.json'
HEALTH = Path('/usr/local/lib/hometunnel-v6/service-health-v6.sh')
BACKUPS = Path('/var/backups/hometunnel-v6/udpx-1707')
FILES = (MARKER, HELPER, ROUTES, HEALTH, m.UNIT_FILE, m.SCRIPT, m.STATE)


def expected_rules(interface, reserved=False):
    match=lambda left,right: {'match':dict(op='==',left=left,right=right)}
    iif=match({'meta':{'key':'iifname'}},interface)
    port=lambda value:match({'payload':{'protocol':'udp','field':'dport'}},value)
    direct=[53,443,1194]+([1707] if reserved else [])+[4000]
    socks={'set':[{'range':[1195,1706]},{'range':[1708,3999]}]} if reserved else {'range':[1195,3999]}
    return [[iif,port({'set':direct}),{'accept':None}],
            [iif,port({'range':[6000,19999]}),{'dnat':{'port':5667}}],
            [iif,port({'range':[20000,50000]}),{'dnat':{'port':36712}}],
            [iif,port(socks),{'dnat':{'addr':'169.254.240.2'}}],
            [iif,port({'range':[50001,65535]}),{'dnat':{'port':36717}}],
            [iif,match({'meta':{'key':'l4proto'}},'udp'),{'accept':None}]]


def managed_table(interface, reserved=False):
    data=json.loads(m.run('nft','-j','list','table','ip','hometunnel_v6_udp').stdout)
    rules=[];chains=[]
    for entry in data['nftables']:
        if 'rule' in entry:rules.append(entry['rule']['expr'])
        elif 'chain' in entry:chains.append(entry['chain'])
        elif not ('metainfo' in entry or 'table' in entry):raise ValueError('Objeto inesperado en la tabla administrada')
    if len(chains)!=1 or any(chains[0].get(k)!=v for k,v in dict(name='prerouting',type='nat',hook='prerouting',prio=-100,policy='accept').items()) or rules!=expected_rules(interface,reserved):
        raise ValueError('Las reglas UDP administradas no coinciden con la política ENG reconocida; no se cambió ninguna regla')
    return data


def interface():
    text=(m.BASE/'udp-routing.env').read_text()
    found=re.search(r'^interface=([A-Za-z0-9_.:-]+)$',text,re.M)
    if not found:raise ValueError('Falta la interfaz UDP administrada')
    return found[1]


def external_nat_check():
    data=json.loads(m.run('nft','-j','list','ruleset').stdout)
    data['nftables']=[entry for entry in data['nftables'] if not (entry.get('rule',{}).get('family')=='ip' and entry.get('rule',{}).get('table')=='hometunnel_v6_udp')]
    m.checks.check_nat(data,1707)
    for command in ('iptables-save','iptables-legacy-save'):
        if shutil.which(command):m.checks.check_legacy(m.run(command,'-t','nat').stdout,1707)


def audit():
    data=m.load()
    if data.get('listeners')!=[data['listen']] or data['port']!=1707:
        raise ValueError('Falta el estado UDPX solo en 1707; ejecuta activate para retirar 5455')
    reservation=json.loads(MARKER.read_text())
    if reservation.get('owner')!='eng-udpx-1707' or reservation.get('port')!=1707 or reservation.get('phase')!='active':
        raise ValueError('Falta la reserva administrada')
    managed_table(interface(),True)
    m.audit()
    if m.owns_listener(data['listen'].rsplit(':',1)[0]+':5455'):
        raise ValueError('UDPX todavía es propietario del puerto heredado 5455')


def verify_restored(data):
    m.checks.backend()
    m.run('systemctl','is-active','--quiet',m.UNIT)
    m.run('systemctl','is-enabled','--quiet',m.UNIT)
    m.wait_listeners(data.get('listeners',[data['listen']]))


def rollback(path, internal=False):
    path=Path(path).resolve(strict=True)
    if BACKUPS.resolve() not in path.parents:raise ValueError('Usa un respaldo administrado de UDPX 1707')
    meta=json.loads((path/'transaction.json').read_text())
    if set(meta['files'])!={str(p) for p in FILES}:raise ValueError('La lista de archivos del respaldo es inesperada')
    for item in meta['files'].values():
        if item and (not re.fullmatch(r'[0-9]+',item['file']) or m.checks.sha(path/item['file'])!=item['sha256']):raise ValueError('Falló la suma de verificación del respaldo')
    if m.checks.sha(m.KEY)!=meta['keySHA256']:raise ValueError('La identidad del relay cambió; no se intentó revertir')
    if not internal:
        marker=json.loads(MARKER.read_text()) if MARKER.exists() else {}
        preparing=marker.get('phase')=='preparing' and marker.get('owner')=='eng-udpx-1707' and marker.get('backup')==str(path)
        if preparing:
            for name,digest in meta['planned'].items():
                p=Path(name);old=meta['files'][name]
                if not p.is_file() or m.checks.sha(p) not in (digest,old['sha256'] if old else None):raise ValueError('Cambió un archivo de la migración interrumpida; revísalo antes de revertir: '+name)
        else:
            data=m.load()
            if data.get('migration1707Backup')!=str(path):
                if all((not Path(name).exists()) if item is None else (Path(name).is_file() and m.checks.sha(Path(name))==item['sha256']) for name,item in meta['files'].items()):
                    managed_table(meta['interface'],meta.get('previousReserved',False));verify_restored(m.load());print('La migración ya se revirtió; no se modificó ningún servicio.');return
                raise ValueError('El respaldo no corresponde a la migración actual')
            managed_table(meta['interface'],True)
            for name,digest in meta.get('installed',{}).items():
                if not Path(name).is_file() or m.checks.sha(Path(name))!=digest:raise ValueError('Cambió un archivo administrado de la migración; revísalo antes de revertir: '+name)
    table=(path/'table.nft').read_bytes()
    if m.checks.sha(path/'table.nft')!=meta['tableSHA256']:raise ValueError('Falló la suma de verificación del respaldo de la tabla')
    m.run('systemctl','stop',m.UNIT)
    for name,item in meta['files'].items():
        p=Path(name)
        if item is None:p.unlink(missing_ok=True)
        else:m.checks.atomic(p,(path/item['file']).read_bytes(),item['mode'])
    with open(path/'restore.nft','wb') as handle:handle.write(b'delete table ip hometunnel_v6_udp\n'+table)
    m.run('nft','-c','-f',str(path/'restore.nft'))
    m.run('nft','-f',str(path/'restore.nft'))
    m.run('systemctl','daemon-reload')
    m.run('systemctl','start',m.UNIT)
    restored=m.load()
    m.wait_listeners(restored.get('listeners',[restored['listen']]))
    verify_restored(restored)
    print('Se restauraron los listeners y el enrutamiento UDPX anteriores; se conservó la identidad del relay.')


def activate():
    data=m.load();m.audit()
    host=data['listen'].rsplit(':',1)[0]
    reserved=MARKER.exists()
    iface=interface()
    if reserved:
        reservation=json.loads(MARKER.read_text())
        if reservation.get('owner')!='eng-udpx-1707' or reservation.get('port')!=1707 or reservation.get('phase')!='active':
            raise ValueError('La reserva no está activa; revisa o revierte la migración pendiente')
        managed_table(iface,True)
        if data.get('listeners')==[host+':1707'] and data['port']==1707:
            audit();print('UDPX ya está configurado solo en 1707; no se reinició.');return
        if data.get('listeners')!=[host+':1707',host+':5455'] or data['port']!=1707:
            raise ValueError('Estado existente del listener UDPX desconocido')
    else:
        _,port=m.checks.endpoint(data['listen'])
        if port!=5455:raise ValueError('Se esperaba el listener heredado administrado en 5455')
        managed_table(iface)
        if m.run('ss','-Hlunp','sport = :1707').stdout.strip():raise ValueError('El puerto 1707 ya está ocupado')
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as probe:probe.bind((host,1707))
    external_nat_check()
    if HELPER.is_symlink() or not HELPER.is_file():raise ValueError('Falta el helper de enrutamiento UDP administrado')
    unit=m.UNIT_FILE.read_text()
    accepted_units={m.unit_text(host,5455),m.unit_text(host,1707)}
    # Older ENG releases used the former relay's single/dual-port arguments.
    legacy_unit=(unit.startswith('# ENG-UDPX-confirmed-v1\n') and
                 unit.count('--port 5455')==1 and
                 unit.count('--extra-port') in (0,1) and
                 ('--extra-port 1707' in unit or '--extra-port' not in unit))
    if unit not in accepted_units and not legacy_unit:
        raise ValueError('Unidad UDPX desconocida')
    new_unit=m.unit_text(host,1707)
    health_body=None
    if HEALTH.exists():
        health=HEALTH.read_text()
        if 'udpx-1707-reservation.json' not in health:
            if health.count('check() {\n')!=1:raise ValueError('Helper de salud desconocido; revísalo antes de migrar')
            health=health.replace('check() {\n','check() {\n  if [[ ${1:-} == hometunnel-udpx.service && -s /etc/hometunnel-v6/udpx-1707-reservation.json ]] && grep -q \'"phase": "preparing"\' /etc/hometunnel-v6/udpx-1707-reservation.json; then return 0; fi\n')
        health_body=health.encode()
    BACKUPS.mkdir(parents=True,exist_ok=True,mode=0o700)
    backup=BACKUPS/(time.strftime('%Y%m%dT%H%M%SZ',time.gmtime())+'-'+uuid.uuid4().hex[:8]);backup.mkdir(mode=0o700)
    meta=dict(interface=iface,previousReserved=reserved,keySHA256=m.checks.sha(m.KEY),files={})
    for i,p in enumerate(FILES):
        if p.is_symlink():raise ValueError('Se rechaza el enlace simbólico: '+str(p))
        meta['files'][str(p)]=None
        if p.exists():
            m.checks.atomic(backup/str(i),p.read_bytes(),0o600)
            meta['files'][str(p)]=dict(file=str(i),sha256=m.checks.sha(p),mode=p.stat().st_mode&0o777)
    m.checks.atomic(backup/'table.nft',m.run('nft','list','table','ip','hometunnel_v6_udp').stdout.encode(),0o600)
    meta['tableSHA256']=m.checks.sha(backup/'table.nft')
    import hashlib
    if m.checks.sha(m.SOURCE)!=m.SOURCE_SHA256:raise ValueError('La suma de verificación del servidor UDPX de JotchuaST no coincide')
    meta['planned']={str(HELPER):hashlib.sha256((ROOT/'udp-routing.sh').read_bytes()).hexdigest(),str(m.SCRIPT):m.SOURCE_SHA256,str(m.UNIT_FILE):hashlib.sha256(new_unit.encode()).hexdigest()}
    if health_body is not None:meta['planned'][str(HEALTH)]=hashlib.sha256(health_body).hexdigest()
    m.checks.atomic(backup/'transaction.json',json.dumps(meta).encode(),0o600)
    print('Respaldo: '+str(backup),flush=True)
    try:
        m.checks.atomic(HELPER,(ROOT/'udp-routing.sh').read_bytes(),0o700)
        marker=dict(schema=1,owner='eng-udpx-1707',port=1707,phase='preparing',backup=str(backup))
        m.checks.atomic(MARKER,json.dumps(marker).encode(),0o600)
        if health_body is not None:m.checks.atomic(HEALTH,health_body,0o755)
        env=dict(os.environ,V6_STATE_DIR=str(m.BASE),V6_PUBLIC_INTERFACE=iface)
        m.run('bash',str(HELPER),'check',env=env)
        m.run('bash',str(HELPER),'apply',env=env)
        m.run('systemctl','stop',m.UNIT)
        m.checks.atomic(m.SCRIPT,m.SOURCE.read_bytes(),0o644)
        m.checks.atomic(m.UNIT_FILE,new_unit.encode(),0o644)
        data.update(implementationCommit=m.SOURCE_COMMIT,port=1707,listen=host+':1707',listeners=[host+':1707'],migration1707Backup=str(backup),scriptSHA256=m.checks.sha(m.SCRIPT),unitSHA256=m.checks.sha(m.UNIT_FILE))
        m.checks.atomic(m.STATE,json.dumps(data).encode(),0o600)
        m.run('systemctl','daemon-reload');m.run('systemctl','start',m.UNIT)
        m.wait_listeners(data['listeners'])
        if m.owns_listener(host+':5455'):raise ValueError('UDPX todavía es propietario del puerto heredado 5455')
        marker['phase']='active'
        m.checks.atomic(MARKER,json.dumps(marker).encode(),0o600)
        audit()
        if m.checks.sha(m.KEY)!=meta['keySHA256']:raise ValueError('La identidad cambió inesperadamente')
        meta['installed']={str(p):m.checks.sha(p) for p in FILES if p.exists()}
        m.checks.atomic(backup/'transaction.json',json.dumps(meta).encode(),0o600)
    except BaseException as original:
        print('Falló la activación: '+str(original),file=sys.stderr)
        try:
            rollback(backup,internal=True)
        except BaseException as recovery:
            raise ValueError('Falló la activación: '+str(original)+'; también falló la reversión: '+str(recovery)+'; se conservó el respaldo: '+str(backup)) from original
        raise
    print('Permite UDP 1707 en el firewall del proveedor/host si hace falta. No se modificaron reglas INPUT.')
    print('Para revertir: bash ./udpx-1707.sh rollback '+str(backup))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest='action',required=True)
    for action in ('activate','audit'):sub.add_parser(action)
    sub.add_parser('rollback').add_argument('backup')
    args=parser.parse_args()
    if sys.platform!='linux' or os.geteuid()!=0:raise ValueError('Ejecuta como root en Linux')
    os.umask(0o077)
    import fcntl
    with open('/run/lock/hometunnel-udpx.lock','w') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        if args.action=='activate':activate()
        elif args.action=='audit':audit()
        else:rollback(args.backup)


if __name__=='__main__':
    try:main()
    except (ValueError,OSError,subprocess.SubprocessError) as error:raise SystemExit('UDPX 1707: '+str(error))
