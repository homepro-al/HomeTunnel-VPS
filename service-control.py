#!/usr/bin/env python3
"""Explicit ENG start/stop controls with persistent operator-stop intent."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

UNIT_DIR=Path('/etc/systemd/system')
GROUPS={
 'bhttp':('frontend compartido BHTTP v1/v2','hometunnel-bhttp.service hometunnel-bhttp2.service hometunnel-bhttp-mux.service'),
 'bhttp1':('backend BHTTP v1','hometunnel-bhttp.service'),
 'bhttp2':('solo backend BHTTP v2','hometunnel-bhttp2.service'),
 'slipstream':('backend Slipstream','hometunnel-slipstream.service'),
 'hysteria1':('Hysteria 1','hysteria1-server.service'),
 'zivpn':('ZiVPN','zivpn.service'),
 'udpcustom':('UDP Custom','hometunnel-udp-custom.service'),
 'fastdns':('FAST DNS','hometunnel-fastdns.service'),
 'udpx':('UDPx','hometunnel-udpx.service'),
 'masterdns':('MasterDNS','hometunnel-masterdns.service'),
 'icmp':('ICMP + SSH experimental','hometunnel-icmp.service'),
}

def run(*args,check=True):return subprocess.run(list(args),check=check,capture_output=True,text=True)

def group_units(group,state):
    if group=='bhttp' and not (Path(state)/'bhttp2-state.json').exists():
        return ['hometunnel-bhttp.service','hometunnel-bhttp-alt.socket']
    return GROUPS[group][1].split()

def summary(group,state):
    units=group_units(group,state)
    installed=[u for u in units if run('systemctl','cat',u,check=False).returncode==0]
    if not installed:return 'No instalado'
    states=[run('systemctl','is-active',u,check=False).stdout.strip() for u in installed]
    active=sum(s=='active' for s in states)
    if active==len(units):return 'Activo'
    if active:return 'Parcialmente activo'
    if 'failed' in states:return 'Falló'
    if 'activating' in states:return 'Iniciando'
    if 'deactivating' in states:return 'Deteniendo'
    if all(s in ('inactive','failed') for s in states):
        stopped=any((Path(state)/'stopped-services'/u).exists() for u in installed)
        return 'Detenido por ti' if stopped else 'Detenido'
    return 'Desconocido'

def menu_status(state):
    choices=[('hysteria1','Hysteria 1'),('slipstream','Slipstream'),('zivpn','ZiVPN'),
             ('udpcustom','UDP Custom'),('bhttp1','Solo BHTTP v1'),('bhttp2','Solo BHTTP v2'),
             ('bhttp','BHTTP v1/v2 y frontend compartido'),('fastdns','FAST DNS'),('udpx','UDPx'),('masterdns','MasterDNS'),('icmp','ICMP + SSH experimental')]
    for number,(group,label) in enumerate(choices,1):
        print(str(number)+'\t'+label+'\t'+summary(group,state))

def control(action,group,state):
    if group not in GROUPS:raise ValueError('Protocolo administrado desconocido')
    state=Path(state).resolve()
    if not re.fullmatch(r'/[A-Za-z0-9_./-]+',state.as_posix()):raise ValueError('La ruta del estado debe ser absoluta en Linux y no contener espacios')
    units=GROUPS[group][1].split()
    if group=='bhttp' and not (state/'bhttp2-state.json').exists():
        units=['hometunnel-bhttp.service','hometunnel-bhttp-alt.socket','hometunnel-bhttp-alt.service']
    units=[u for u in units if run('systemctl','cat',u,check=False).returncode==0]
    if not units:raise ValueError('Este protocolo no está instalado')
    stopped=state/'stopped-services'
    if action=='status':
        for unit in units:
            active=run('systemctl','is-active',unit,check=False).stdout.strip()
            translated={'active':'activo','inactive':'inactivo','failed':'falló','activating':'iniciando','deactivating':'deteniendo'}.get(active,active)
            print(unit+': '+translated+(' (detenido por el operador)' if (stopped/unit).exists() else ''))
        return
    stopped.mkdir(parents=True,exist_ok=True,mode=0o755)
    for unit in units:
        marker=stopped/unit
        dropin=UNIT_DIR/(unit+'.d')/'95-eng-operator-stop.conf'
        text='# ENG-OPERATOR-STOP\n[Unit]\nConditionPathExists=!'+marker.as_posix()+'\n'
        if dropin.exists() and dropin.read_text()!=text:raise ValueError('Regla de detención no administrada: '+str(dropin))
    # Publish every stop condition before stopping any dependency. Conditions
    # prevent Wants/Requires from reviving a deliberately stopped backend at boot.
    for unit in units:
        marker=stopped/unit;dropin=UNIT_DIR/(unit+'.d')/'95-eng-operator-stop.conf'
        if action=='stop':
            marker.write_text('Stopped by ENG service controls\n');marker.chmod(0o644)
            dropin.parent.mkdir(parents=True,exist_ok=True);dropin.write_text('# ENG-OPERATOR-STOP\n[Unit]\nConditionPathExists=!'+marker.as_posix()+'\n');dropin.chmod(0o644)
        else:
            if marker.exists():marker.unlink()
            if dropin.exists():dropin.unlink()
    run('systemctl','daemon-reload')
    if action=='stop':
        for unit in reversed(units):run('systemctl','stop',unit)
        for unit in units:
            if run('systemctl','is-active','--quiet',unit,check=False).returncode==0:raise ValueError('El servicio sigue activo: '+unit)
        print('Se detuvo '+GROUPS[group][0]+'. Inícialo desde este menú para reanudar; se conservaron las cuentas y la configuración.')
    else:
        for unit in units:
            if unit=='hometunnel-bhttp-alt.service':continue # socket-activated
            run('systemctl','enable','--now',unit)
            run('systemctl','is-active','--quiet',unit)
            run('systemctl','is-enabled','--quiet',unit)
        print('Se inició '+GROUPS[group][0]+'.')

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=['start','stop','status','list','menu-status'])
    parser.add_argument('group',nargs='?',choices=GROUPS)
    args=parser.parse_args()
    if args.action=='list':print(json.dumps([{'key':k,'label':v[0]} for k,v in GROUPS.items()]));return
    if sys.platform!='linux' or os.geteuid()!=0:raise ValueError('Run as root on Linux')
    if args.action=='menu-status':menu_status(os.environ.get('V6_STATE_DIR','/etc/hometunnel-v6'));return
    if not args.group:raise ValueError('Choose a protocol')
    control(args.action,args.group,os.environ.get('V6_STATE_DIR','/etc/hometunnel-v6'))

if __name__=='__main__':
    try:main()
    except (ValueError,OSError,subprocess.CalledProcessError) as error:raise SystemExit('Service control failed: '+str(error))
