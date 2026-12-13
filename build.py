#!/usr/bin/env python3
"""Rebuild the one-click script from readable source without cloud access."""
import base64,hashlib,re,subprocess,textwrap
from pathlib import Path
root=Path(__file__).resolve().parent
src=root/'src'
s=(src/'controller.sh').read_text()
files={'R5':'r5.sh','ADDON':'addon.sh','GUARD':'guard.py','SERVICE':'hy2-egress-guard.service','TIMER':'hy2-egress-guard.timer','GATE':'90-egress-guard.conf','WORKER':'worker.sh.in'}
for key,name in files.items():
    b=(src/name).read_bytes()
    if key=='R5':
        s=re.sub(r"^R5_SHA='[0-9a-f]{64}'$",lambda _:"R5_SHA='"+hashlib.sha256(b).hexdigest()+"'",s,flags=re.M)
        s=re.sub(r'^R5_SIZE=\d+$',lambda _:'R5_SIZE='+str(len(b)),s,flags=re.M)
    content='\n'.join(textwrap.wrap(base64.b64encode(b).decode(),76))
    slot=f'# PAYLOAD_{key}_START\nUNPACKED\n# PAYLOAD_{key}_END'
    if s.count(slot)!=1: raise SystemExit(f'Invalid payload slot {key}')
    s=s.replace(slot,f'# PAYLOAD_{key}_START\n{content}\n# PAYLOAD_{key}_END')
out=root/'gcp-hy2-r6-oneclick.sh'
out.write_text(s);out.chmod(0o755)
subprocess.run(['bash','-n',str(out)],check=True)
subprocess.run(['bash',str(out),'--check-package'],check=True)
print('BUILD_READY',out,hashlib.sha256(out.read_bytes()).hexdigest())
