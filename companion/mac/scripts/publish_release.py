"""Publish one owner-confirmed, locally bound native app release."""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from .share import share_app, find_gh


def publish(workspace, name, namespace, repository, gh=None):
    gh = gh or find_gh()
    def run(args, **kw):
        result = subprocess.run(args, capture_output=True, text=True, timeout=600, **kw)
        if result.returncode:
            raise RuntimeError((result.stderr or result.stdout or 'Command failed')[-1400:])
        return result.stdout
    owner = json.loads(run([gh, 'api', 'user']))['login']
    expected = owner + '/' + name + ('-' + namespace if namespace else '')
    if repository != expected:
        raise ValueError('This repository does not match the selected app and connected GitHub account.')
    root = Path(workspace).resolve()
    if not (root / 'apps' / name / 'Cargo.toml').is_file():
        raise ValueError('This project needs a native Rust build first. Use Copy release instructions with your coding agent to prepare it.')
    tools = Path(__file__).resolve().parents[3] / 'tools'
    env = dict(os.environ, VIOLET_ARCH='aarch64')
    raw = run([sys.executable, str(tools/'agent_build.py'), 'build', name, str(root)], env=env)
    result = json.loads(raw.strip().splitlines()[-1])
    if not result.get('ok'):
        raise ValueError('The native build did not finish.')
    artifact = Path(result['path']).resolve()
    if not artifact.is_relative_to(root/'target'):
        raise ValueError('Build output is outside this project.')
    data = artifact.read_bytes()
    if not (64 <= len(data) <= 32*1024*1024 and data[:6] == b'\x7fELF\x02\x01' and data[18:20] == b'\xb7\x00'):
        raise ValueError('The build is not a compatible native AArch64 app.')
    # The same native file passes the ordinary Preview install/launch path before upload.
    support = root.parents[2] if root.parent.parent.name == 'phones' else None
    if support is None:
        raise ValueError('Open this project in Violet Preview before publishing.')
    ctl = [sys.executable, str(tools/'violet_emu.py'), 'ctl', '--support-dir', str(support)]
    installed = json.loads(run(ctl+['apps','install',name,str(artifact),'--launch']))
    if not installed.get('ok'):
        raise ValueError('Preview could not install this build.')
    shared = share_app(root, name, namespace=namespace, gh=gh)
    if not shared.get('ok') or shared.get('repository') != repository:
        raise ValueError(shared.get('reason','Could not publish the project source.'))
    tag = 'v'+datetime.now(timezone.utc).strftime('%Y.%m.%d.%H%M%S')
    with tempfile.TemporaryDirectory(prefix='violet-release-') as td:
        file = Path(td)/(name+'-violet-aarch64.elf')
        file.write_bytes(data)
        file.chmod(0o755)
        digest = hashlib.sha256(data).hexdigest()
        checksum = Path(td)/'SHA256SUMS'
        checksum.write_text(digest+'  '+file.name+'\n')
        run([gh,'release','create',tag,str(file),str(checksum),'--repo',repository,'--title',name+' '+tag,'--notes','Native AArch64 VioletOS app. Built and installed in Violet Agent Preview. See SHA256SUMS for the release artifact.'])
        release = json.loads(run([gh,'api','repos/'+repository+'/releases/tags/'+tag]))
        asset = next(a for a in release['assets'] if a['name']==file.name)
        import urllib.request
        with urllib.request.urlopen(asset['browser_download_url'], timeout=90) as response:
            downloaded = response.read(32*1024*1024+1)
        if hashlib.sha256(downloaded).hexdigest()!=digest:
            raise ValueError('The public release download did not match the tested build.')
    return {'ok':True,'url':release['html_url'],'listed':True}


def main():
    p=argparse.ArgumentParser()
    for key in ['workspace','name','namespace','repository']:
        p.add_argument('--'+key,required=True)
    p.add_argument('--owner-confirmed',action='store_true')
    a=p.parse_args()
    try:
        if not a.owner_confirmed:
            raise ValueError('Confirm publication in Violet first.')
        result=publish(a.workspace,a.name,a.namespace,a.repository)
    except Exception as error:
        result={'ok':False,'reason':str(error)}
    print(json.dumps(result))
    return 0 if result['ok'] else 1

if __name__=='__main__':
    sys.exit(main())
