#!/usr/bin/env bash
# GCP HY2 R6.0 candidate | single-file packer + Cloud Shell deployer
# Public edition: generated from readable source; use build.py.
# Default is plan-only; no cloud changes without --apply and interactive confirmation.
set -euo pipefail
set +x
exec python3 -c "$(cat <<'PY_R6_CONTROLLER'
import argparse, base64, hashlib, json, os, re, shlex, shutil, subprocess, sys, tempfile, time, textwrap, zipfile, tarfile, io
from pathlib import Path
from datetime import datetime, timezone
SOURCE=Path(sys.argv[1]).resolve()
SELF=SOURCE.read_text(encoding='utf8')
R5_SHA='e1427ce6ec4f7ab100e24f2e67a91e02262253d6c3e126696d0de9161ef9017f'
R5_SIZE=61845
VERSION='R6.0-candidate'
LOG=None
STAGE='initial'

def die(msg): raise RuntimeError(msg)
def require(ok,msg):
    if not ok: die(msg)
def sha(b): return hashlib.sha256(b).hexdigest()
def payload(name):
    s=re.search(r'^# PAYLOAD_'+re.escape(name)+r'_START\n(.*?)^# PAYLOAD_'+re.escape(name)+r'_END$',SELF,re.M|re.S)
    require(s is not None,'Missing embedded payload '+name)
    content=''.join(s.group(1).split())
    if content=='UNPACKED': return None
    try: return base64.b64decode(content,validate=True)
    except Exception: die('Corrupt payload '+name)
def b64(b): return '\n'.join(textwrap.wrap(base64.b64encode(b).decode(),76))
def r5_check(b):
    require(len(b)==R5_SIZE and sha(b)==R5_SHA,'R5 source size/SHA mismatch. Rebuild the package from the public source.')
    return b

def write_private(p,b,mode=0o600):
    p=Path(p); require(not p.is_symlink(),f'Refuse symlink {p}')
    if p.exists():
        require(p.is_file() and p.read_bytes()==b,f'Existing file differs: {p}; choose another output path')
        os.chmod(p,mode);return
    fd=os.open(p,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,mode)
    try:
        with os.fdopen(fd,'wb') as f:f.write(b); f.flush(); os.fsync(f.fileno())
    except BaseException:
        p.unlink(missing_ok=True); raise

def get_r5(path=None):
    r=payload('R5')
    if r is not None:return r5_check(r)
    p=Path(path or '~/gcp-hy2-r5-all-in-one.sh').expanduser()
    require(p.is_file(),f'R5 not embedded. Run python3 build.py in the public source tree (source: {p}).')
    return r5_check(p.read_bytes())

def pack(r5path,outpath):
    r=get_r5(r5path)
    # Preserve exact R5 bytes. No network, cloud API, SSH or VM writes.
    if payload('R5') is None:
        s,n=re.subn(r'(?m)(^# PAYLOAD_R5_START\n)UNPACKED\n(^# PAYLOAD_R5_END$)',lambda m:m[1]+b64(r)+'\n'+m[2],SELF)
        require(n==1,'Invalid R5 pack slot')
    else:s=SELF
    output=Path(outpath or '~/gcp-hy2-r6-oneclick.sh').expanduser().absolute()
    require(output!=SOURCE or payload('R5') is not None,'Do not overwrite the builder')
    # Syntax and readback are real local checks, not a cloud deployment.
    with tempfile.TemporaryDirectory(prefix='r6-pack-') as td:
        p=Path(td)/'candidate.sh';p.write_text(s,encoding='utf8')
        subprocess.run(['bash','-n',str(p)],check=True)
        subprocess.run(['bash',str(p),'--check-package'],check=True)
    write_private(output,s.encode(),0o700)
    require(output.read_bytes()==s.encode(),'Packed output readback mismatch')
    print(f'PACK_READY {output}\nSHA256 {sha(output.read_bytes())}\nNo cloud or VM changes. Save/download this packed file for future accounts.')

def stage(name):
    global STAGE
    STAGE=name; print(f'[{VERSION}] {name}',flush=True)
    if LOG:
        with LOG.open('a') as f:f.write(json.dumps({'utc':datetime.now(timezone.utc).isoformat(),'stage':name,'event':'START'})+'\n')
def event(kind,**fields):
    if LOG:
        with LOG.open('a') as f:f.write(json.dumps({'utc':datetime.now(timezone.utc).isoformat(),'stage':STAGE,'event':kind,**fields})+'\n')
def cmd(args,capture=False,timeout=300,check=True):
    try:p=subprocess.run([str(x) for x in args],text=True,stdout=subprocess.PIPE if capture else None,timeout=timeout,check=False)
    except subprocess.TimeoutExpired: die(f'{STAGE}: command timed out; inspect actual state before retry')
    if p.returncode:
        event('COMMAND_FAILED',exit_code=p.returncode,command=' '.join(str(x) for x in args[:3]))
        if check:die(f'{STAGE}: command exited {p.returncode}; see terminal error and run log')
    return p

def gjson(args,project):
    p=cmd(['gcloud',*args,'--project='+project,'--format=json','--quiet'],True)
    try:return json.loads(p.stdout)
    except Exception:die('gcloud did not return valid JSON')
def g(args,project,**kw):return cmd(['gcloud',*args,'--project='+project,'--quiet'],**kw)

def cloud_list(project):return gjson(['compute','instances','list'],project)
def find_target(rows,name,zone):
    found=[r for r in rows if r.get('name')==name and r.get('zone','').rsplit('/',1)[-1]==zone]
    require(len(found)<=1,'Ambiguous VM'); return found[0] if found else None

def validate_instance(j,disk,addresses,project,zone,name):
    require(j.get('name')==name and j.get('zone','').rsplit('/',1)[-1]==zone and j.get('status')=='RUNNING','Expected running VM identity')
    require(j.get('machineType','').rsplit('/',1)[-1]=='e2-micro','Machine type must be e2-micro')
    scheduling=j.get('scheduling',{}); require(scheduling.get('provisioningModel','STANDARD')=='STANDARD' and not scheduling.get('preemptible',False),'Spot/preemptible not allowed')
    require(not j.get('resourcePolicies') and not j.get('guestAccelerators') and not j.get('canIpForward',False),'Unexpected instance resource policy/accelerator/IP forwarding')
    ns=j.get('networkInterfaces',[]); require(len(ns)==1,'Exactly one NIC required'); n=ns[0]
    ac=n.get('accessConfigs',[]); require(len(ac)==1 and not n.get('ipv6AccessConfigs') and n.get('stackType','IPV4_ONLY')=='IPV4_ONLY','One external IPv4 only')
    require(ac[0].get('networkTier')=='STANDARD' and ac[0].get('type')=='ONE_TO_ONE_NAT','Standard Tier external IPv4 required')
    import ipaddress
    ip=ac[0].get('natIP',''); require(ipaddress.ip_address(ip).version==4,'Missing IPv4')
    require(not any(x.get('address')==ip for x in addresses),'Static/reserved IPv4 not allowed')
    network=n.get('network',''); require('/projects/'+project+'/global/networks/' in network,'Shared VPC / foreign project not supported')
    ds=j.get('disks',[]); require(len(ds)==1 and ds[0].get('boot') and ds[0].get('autoDelete'),'Exactly one auto-delete boot disk required')
    require(disk.get('type','').rsplit('/',1)[-1]=='pd-standard' and str(disk.get('sizeGb'))=='30','Boot disk must be 30 GB pd-standard')
    require(not disk.get('resourcePolicies') and not disk.get('sourceSnapshot'),'Snapshot/scheduled disk policy not supported')
    image=disk.get('sourceImage',''); licenses=' '.join(disk.get('licenses',[])+ds[0].get('licenses',[]))
    require(('/projects/debian-cloud/' in image and '/images/debian-13' in image) or ('debian-cloud' in licenses and 'debian-13' in licenses),'No Debian 13 image/license evidence; review manually')
    iid=str(j.get('id',''));require(re.fullmatch(r'[0-9]{1,25}',iid),'Invalid instance ID')
    return {'ID':iid,'PROJECT':project,'ZONE':zone,'NAME':name,'IP':ip,'LABEL':name,'NETWORK':network.rsplit('/',1)[-1]}

def actual_instance(project,zone,name):
    j=gjson(['compute','instances','describe',name,'--zone='+zone],project)
    ds=j.get('disks',[]);require(len(ds)==1 and ds[0].get('boot'),'Expected single boot disk')
    d=gjson(['compute','disks','describe',ds[0]['source'].rsplit('/',1)[-1],'--zone='+zone],project)
    a=gjson(['compute','addresses','list'],project)
    ident=validate_instance(j,d,a,project,zone,name)
    subnet=j['networkInterfaces'][0].get('subnetwork','')
    if subnet:
        sb=gjson(['compute','networks','subnets','describe',subnet.rsplit('/',1)[-1],'--region='+zone.rsplit('-',1)[0]],project)
        require(not sb.get('enableFlowLogs',False) and not sb.get('logConfig',{}).get('enable',False),'Subnet VPC Flow Logs enabled; review possible costs, will not change shared subnet')
    return j,ident

def rule_matches(r,network,tag):
    return (r.get('network','').rsplit('/',1)[-1]==network and r.get('direction')=='INGRESS' and not r.get('disabled',False)
            and sorted(r.get('targetTags',[]))==[tag] and sorted(r.get('sourceRanges',[]))==['0.0.0.0/0']
            and r.get('allowed')==[{'IPProtocol':'udp','ports':['443']}] and not r.get('denied')
            and not r.get('sourceTags') and not r.get('sourceServiceAccounts') and not r.get('targetServiceAccounts')
            and not r.get('logConfig',{}).get('enable',False))
def firewall(project,zone,name,ident):
    iid=ident['ID']; network=ident['NETWORK']; tag='hy2-r6-'+iid; rule='allow-hy2-r6-'+iid+'-udp443'
    rows=cloud_list(project); target=find_target(rows,name,zone); require(target and str(target['id'])==iid,'VM changed before firewall')
    rules=gjson(['compute','firewall-rules','list'],project)
    own=[r for r in rules if r.get('name')==rule]
    require(not own or rule_matches(own[0],network,tag),'Conflicting dedicated firewall rule; no overwrite')
    other_tags={t for r in rows if str(r.get('id'))!=iid for t in r.get('tags',{}).get('items',[])}
    require(tag not in other_tags,'Dedicated tag assigned to another VM')
    tags=target.get('tags',{}).get('items',[])
    # Reuse an already-present equivalent rule scoped to a tag unique to this VM.
    for t in tags:
        if t not in other_tags and any(rule_matches(r,network,t) for r in rules):
            print('Scoped existing UDP443 ingress reused:',t);return
    if tag not in tags:g(['compute','instances','add-tags',name,'--zone='+zone,'--tags='+tag],project)
    if not own:g(['compute','firewall-rules','create',rule,'--network='+network,'--direction=INGRESS','--priority=1000','--action=ALLOW','--rules=udp:443','--source-ranges=0.0.0.0/0','--target-tags='+tag,'--description=HY2 R6 dedicated UDP443 ingress'],project)
    j=gjson(['compute','instances','describe',name,'--zone='+zone],project)
    r=gjson(['compute','firewall-rules','describe',rule],project)
    require(str(j['id'])==iid and tag in j.get('tags',{}).get('items',[]) and rule_matches(r,network,tag),'Firewall readback failed')
    print('SCOPED_UDP443 PASS')

def render_worker(r5,ident):
    s=payload('WORKER').decode()
    m={k:shlex.quote(ident[k]) for k in ['ID','PROJECT','ZONE','NAME','IP','LABEL']}
    m['R5_SHA']=sha(r5)
    for key,pname in [('R5','R5'),('ADDON','ADDON'),('GUARD','GUARD'),('SERVICE','SERVICE'),('TIMER','TIMER'),('GATE','GATE')]:m[key+'_B64']=b64(r5 if key=='R5' else payload(pname))
    for key,value in m.items():
        require(s.count('@'+key+'@')==1,'Worker template mismatch '+key)
        s=s.replace('@'+key+'@',value)
    require(not re.search(r'@[A-Z0-9_]+@',s),'Unresolved worker placeholder')
    return s.encode()

def ssh_args(name,zone,iap=False):
    a=['compute','ssh',name,'--zone='+zone,'--ssh-flag=-oConnectTimeout=10']
    if iap:a.append('--tunnel-through-iap')
    return a

def scp_args(zone,iap=False):
    a=['compute','scp','--zone='+zone]
    if iap:a.append('--tunnel-through-iap')
    return a

def validate_package(require_r5=False):
    r5=payload('R5'); require(r5 is not None or not require_r5,'Package not packed')
    if r5 is not None:r5_check(r5)
    with tempfile.TemporaryDirectory(prefix='r6-check-') as td:
        d=Path(td); addon=d/'addon.sh';addon.write_bytes(payload('ADDON')); subprocess.run(['bash','-n',str(addon)],check=True)
        # Compile the two embedded Python blocks in the source-derived add-on.
        text=addon.read_text(); blocks=re.findall(r"<<'(PY|PYEOF)'\n(.*?)^\1$",text,re.M|re.S); require(len(blocks)==2,'Unexpected add-on Python block count')
        for i,(_,s) in enumerate(blocks):compile(s,f'addon-block-{i}','exec')
        guard=d/'guard.py'; guard.write_bytes(payload('GUARD')); compile(guard.read_text(),'guard','exec');subprocess.run([sys.executable,str(guard),'self-test'],check=True)
        w=render_worker(r5 or b'#!/bin/bash\nexit 0\n',dict(ID='12345',PROJECT='example-project',ZONE='us-west1-a',NAME='hy2-oregon',IP='192.0.2.1',LABEL='hy2-oregon'))
        worker=d/'worker.sh';worker.write_bytes(w);subprocess.run(['bash','-n',str(worker)],check=True)
        for i,(_,s) in enumerate(re.findall(r"<<'(PY)'\n(.*?)^\1$",worker.read_text(),re.M|re.S)):compile(s,f'worker-block-{i}','exec')
        if r5 is not None:
            p=d/'r5.sh';p.write_bytes(r5);subprocess.run(['bash','-n',str(p)],check=True)
            m=re.search(r"<<'PY_R5_INSTALLER'\n(.*?)^PY_R5_INSTALLER$",r5.decode(),re.M|re.S);require(m is not None,'R5 source structure mismatch');compile(m[1],'R5 exact source','exec')
    print('PACKAGE_STATIC_CHECK PASS; R5 embedded='+str(r5 is not None))

def main():
    global LOG
    p=argparse.ArgumentParser(prog=SOURCE.name,description='GCP HY2 R6 cost-constrained one-click deployment. Plan by default, fresh VMs only.')
    p.add_argument('--pack',action='store_true',help='Pack the matching public R5 source; no cloud changes')
    p.add_argument('--r5',help='Path to matching public R5 source')
    p.add_argument('--output',help='Packed installer output path')
    p.add_argument('--self-test',action='store_true');p.add_argument('--check-package',action='store_true',help=argparse.SUPPRESS)
    p.add_argument('--mode',choices=['create','install'],help='Create new VM or install on manually-created blank VM')
    p.add_argument('--project');p.add_argument('--zone',default='us-west1-a');p.add_argument('--name',default='hy2-oregon')
    p.add_argument('--apply',action='store_true',help='Actually change the explicitly selected project and VM after confirmation')
    p.add_argument('--allow-shared-project',action='store_true',help='Acknowledge other VM/disks in project may use shared free quota')
    p.add_argument('--iap',action='store_true',help='Use already-configured IAP SSH path; does not create IAP/SSH rules')
    p.add_argument('--mail-account',help='Override original Cloudflare account ID together with sender and recipient')
    p.add_argument('--mail-from');p.add_argument('--mail-to')
    a=p.parse_args(sys.argv[2:])
    if a.self_test or a.check_package:validate_package(a.check_package);return
    if a.pack:pack(a.r5,a.output);return
    if a.mode is None:p.print_help();return
    require(shutil.which('gcloud'),'Run this script in Google Cloud Shell, not inside the VM')
    r5=get_r5(a.r5)
    # Public edition: own mail settings required for apply; never use a shared account.
    if a.apply and not any((a.mail_account,a.mail_from,a.mail_to)):
        require(sys.stdin.isatty(),'Interactive terminal required')
        a.mail_account=input('Your Cloudflare account ID: ').strip()
        a.mail_from=input('Your authorized sender email: ').strip()
        a.mail_to=input('Your authorized recipient email: ').strip()
    if any((a.mail_account,a.mail_from,a.mail_to)):
        require(all((a.mail_account,a.mail_from,a.mail_to)) and re.fullmatch(r'[a-fA-F0-9]{32}',a.mail_account),'All three valid mail settings required')
        require(all(re.fullmatch(r'[^\s@]+@[^\s@]+\.[^\s@]+',x) for x in (a.mail_from,a.mail_to)),'Invalid mail address')
        s,n=re.subn(r'^MAIL_DEFAULTS = \([^\n]+\)$',lambda _: 'MAIL_DEFAULTS = '+repr((a.mail_account,a.mail_from,a.mail_to)),r5.decode(),flags=re.M);require(n==1,'Unexpected R5 mail declaration');r5=s.encode()
    project=a.project or cmd(['gcloud','config','get-value','project'],True).stdout.strip();zone=a.zone;name=a.name
    require(re.fullmatch(r'[a-z][a-z0-9-]{4,62}[a-z0-9]',project or ''),'Select valid Google Cloud project ID')
    require(re.fullmatch(r'(us-west1|us-central1|us-east1)-[a-z]',zone),'Only Always Free eligible US regions allowed')
    require(re.fullmatch(r'[a-z][a-z0-9-]{0,46}[a-z0-9]|[a-z]',name) is not None,'Invalid VM name (max 48 chars)')
    require(sys.stdin.isatty() or not a.apply,'Interactive terminal required for confirmation and hidden mail token')
    logdir=Path.home()/'.gcp-hy2-r6'/'logs';logdir.mkdir(parents=True,exist_ok=True,mode=0o700);os.chmod(logdir,0o700)
    fd,path=tempfile.mkstemp(prefix=datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ-'),suffix='.jsonl',dir=logdir);os.close(fd);LOG=Path(path)
    print('Target:',project,zone,name,'mode='+a.mode,'apply='+str(a.apply));print('Log:',LOG)
    print('Billing: 1 e2-micro + 30 GB standard disk free-tier eligible, Standard 200 GiB/month/account; IPv4 may cost money. Local 190 GB trigger is not a billing hard cap. Other projects/VMs can share quota. No new paid monitoring resources.')
    stage('billing_preflight')
    billing=gjson(['billing','projects','describe',project],project)
    require(billing.get('billingEnabled') is True,'Project has no enabled billing account; register/link billing manually')
    print('Billing linked:',billing.get('billingAccountName','not shown'))
    enabled=gjson(['services','list','--enabled','--filter=config.name=compute.googleapis.com'],project)
    compute_on=any(x.get('config',{}).get('name')=='compute.googleapis.com' for x in enabled)
    if not a.apply and not compute_on:
        print('PLAN_ONLY: Compute API is disabled; apply enables only Compute API after confirmation. Cannot inspect VM until enabled.');return
    if a.apply:
        print('Confirm: new/blank VM only; 190GB local TX in either UTC/Pacific month powers off VM; ephemeral IP may change. Same-month boot blocked when threshold is reached. No production migration.')
        require(input('Type DEPLOY '+name+' to authorize cloud/VM changes: ').strip()=='DEPLOY '+name,'Cancelled; no cloud changes')
    if not compute_on:
        stage('enable_compute_api');g(['services','enable','compute.googleapis.com'],project,timeout=300)
    stage('cloud_inventory')
    rows=cloud_list(project); target=find_target(rows,name,zone)
    other=[r for r in rows if target is None or str(r['id'])!=str(target['id'])]
    disks=gjson(['compute','disks','list'],project)
    own_disks={d.get('source','').split('/projects/',1)[-1] for d in (target or {}).get('disks',[])}
    # Match full resource URLs or names+zone; actual disk identity is checked below.
    foreign=[d for d in disks if d.get('selfLink','').split('/projects/',1)[-1] not in own_disks]
    if other or foreign:
        print(f'WARNING: project has {len(other)} other VM(s) and {len(foreign)} other/unverified disk(s). Free quota is not per-VM.')
        require(a.allow_shared_project,'Refusing to add a node in a shared project without explicit --allow-shared-project')
    if a.mode=='install':require(target is not None,'No matching VM to install')
    if a.mode=='create' and target is not None:require(target.get('labels',{}).get('hy2-r6-managed')=='true','Same name already exists but was not created by R6. Do not overwrite; choose another name or explicit --mode install for blank VM')
    if target is None:
        require(a.mode=='create','Target missing')
        gjson(['compute','networks','describe','default'],project)
        create=['compute','instances','create',name,'--zone='+zone,'--machine-type=e2-micro','--provisioning-model=STANDARD','--image-family=debian-13','--image-project=debian-cloud','--boot-disk-size=30GB','--boot-disk-type=pd-standard','--network=default','--stack-type=IPV4_ONLY','--network-tier=STANDARD','--no-service-account','--no-scopes','--labels=hy2-r6-managed=true','--metadata=block-project-ssh-keys=TRUE']
        print('CREATE PLAN:',shlex.join(['gcloud',*create,'--project='+project]))
        if not a.apply:print('PLAN_ONLY: no cloud/VM writes');return
        stage('create_vm');g(create,project,timeout=600)
    stage('vm_config_readback');j,ident=actual_instance(project,zone,name)
    print('Validated:',json.dumps(ident,ensure_ascii=False))
    if j.get('serviceAccounts'):print('NOTICE: manually-created VM has a service account; preserved. New R6-created VM attaches none.')
    if not a.apply:print('PLAN_ONLY: cloud configuration valid; guest OS not yet inspected, no cloud/VM writes');return
    stage('ssh_access')
    sa=ssh_args(name,zone,a.iap);ca=scp_args(zone,a.iap)
    for i in range(12):
        ret=g(sa+['--command=true'],project,timeout=40,check=False)
        if ret.returncode==0:break
        if i<11:time.sleep(5)
    else:die('SSH unavailable. Existing SSH path/IAM/firewall required; no blanket SSH rule is created.')
    with tempfile.TemporaryDirectory(prefix='r6-deploy-') as td:
        d=Path(td); w=d/('hy2-r6-worker-'+ident['ID']+'.sh'); w.write_bytes(render_worker(r5,ident));w.chmod(0o600)
        subprocess.run(['bash','-n',str(w)],check=True)
        stage('upload_worker');g(ca+[str(w),name+':~/'+w.name],project,timeout=180)
        remote='sudo bash "$HOME/'+w.name+'" '
        stage('remote_preflight');g(sa+['--command='+remote+'plan'],project,timeout=180)
        stage('firewall');firewall(project,zone,name,ident)
        stage('remote_install');g(sa+['--ssh-flag=-tt','--command='+remote+'apply'],project,timeout=1800)
        stage('private_client_download')
        # Private directory per instance ID; do not print auth material or overwrite another node's bundle.
        outdir=Path.home()/'.gcp-hy2-r6'/'clients'/project/(name+'-'+ident['ID']);outdir.mkdir(parents=True,exist_ok=True,mode=0o700);os.chmod(outdir,0o700)
        bundle='hy2-r6-client-'+ident['ID']+'.tar.gz';local=d/bundle
        g(ca+[name+':~/'+bundle,str(local)],project,timeout=180)
        data=local.read_bytes()
        with tarfile.open(fileobj=io.BytesIO(data),mode='r:gz') as t:
            members={x.name:x for x in t.getmembers()};require(set(members)=={'node-uri.txt','server.crt','client.yaml','README.txt'} and all(x.isfile() for x in members.values()),'Unexpected client archive contents')
            require(b'-----BEGIN CERTIFICATE-----' in t.extractfile('server.crt').read(),'Certificate missing')
        dest=outdir/bundle;write_private(dest,data);require(dest.read_bytes()==data,'Client bundle readback failed')
        print('Private client bundle:',dest)
        print('v2rayN: sing-box core, import URI; fixed certificate = full server.crt PEM; SNI hy2.invalid; allowInsecure OFF.')
    stage('complete');event('SERVER_READY',gmail_delivery='NOT_VERIFIED',external_client='NOT_TESTED',natural_timers='NOT_TESTED',reboot='NOT_TESTED',actual_shutdown='NOT_TESTED')
    print('R6_SERVER_READY (server setup/readback complete; external acceptance still required). Log:',LOG)

try:main()
except KeyboardInterrupt:
    event('INTERRUPTED');print('\nInterrupted; inspect actual VM/log before retry. No automatic deletion.',file=sys.stderr);sys.exit(130)
except Exception as e:
    event('FAILED',error_type=type(e).__name__); print('STOP:',str(e) if isinstance(e,RuntimeError) else type(e).__name__,'; stage='+STAGE,'; log='+str(LOG),file=sys.stderr);sys.exit(1)
PY_R6_CONTROLLER
)" "$0" "$@"
: <<'R6_EMBEDDED_PAYLOADS'
# PAYLOAD_R5_START
UNPACKED
# PAYLOAD_R5_END
# PAYLOAD_ADDON_START
UNPACKED
# PAYLOAD_ADDON_END
# PAYLOAD_GUARD_START
UNPACKED
# PAYLOAD_GUARD_END
# PAYLOAD_SERVICE_START
UNPACKED
# PAYLOAD_SERVICE_END
# PAYLOAD_TIMER_START
UNPACKED
# PAYLOAD_TIMER_END
# PAYLOAD_GATE_START
UNPACKED
# PAYLOAD_GATE_END
# PAYLOAD_WORKER_START
UNPACKED
# PAYLOAD_WORKER_END
R6_EMBEDDED_PAYLOADS
