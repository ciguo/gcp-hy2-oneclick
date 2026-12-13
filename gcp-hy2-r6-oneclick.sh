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
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIEhZMiBSNS4wIHJlbGVhc2UgY2FuZGlkYXRlIHwgZXhwbGlj
aXQgZnJlc2gvcmVwYWlyIHwgZGVmYXVsdCByZWFkLW9ubHkgcGxhbgpzZXQgLWV1CmV4ZWMgL3Vz
ci9iaW4vcHl0aG9uMyAtICIkQCIgPDwnUFlfUjVfSU5TVEFMTEVSJwojIS91c3IvYmluL2VudiBw
eXRob24zCiIiIkhZMiBSNSBjYW5kaWRhdGUsIHBsYXRmb3JtLXNwZWNpZmljIHdyYXBwZXIgZ2Vu
ZXJhdGVkIGZyb20gY29tbW9uIHJldmlld2VkIGNvcmUuIiIiCmltcG9ydCBhcmdwYXJzZSwgZGF0
ZXRpbWUgYXMgZHQsIGZjbnRsLCBnZXRwYXNzLCBoYXNobGliLCBpcGFkZHJlc3MsIGpzb24sIG9z
LCByZSwgc2h1dGlsLCBzb2NrZXQsIHN0YXQsIHN1YnByb2Nlc3MsIHN5cywgdGFyZmlsZSwgc2ln
bmFsLCB0ZW1wZmlsZSwgdGltZSwgdXJsbGliLnBhcnNlCmZyb20gcGF0aGxpYiBpbXBvcnQgUGF0
aApQUk9GSUxFID0gJ2djcCcKVkVSU0lPTiA9ICd2Mi4xNC4wJwpCSU4gPSBQYXRoKCcvdXNyL2xv
Y2FsL2Jpbi9oeXN0ZXJpYScpCkNGRyA9IFBhdGgoJy9ldGMvaHlzdGVyaWEvY29uZmlnLnlhbWwn
KQpTRVJWSUNFID0gJ2h5c3RlcmlhLXNlcnZlci5zZXJ2aWNlJwpNT05JVE9SID0gUGF0aCgnL3Vz
ci9sb2NhbC9zYmluL2h5Mi10cmFmZmljLXJlcG9ydC5weScpCk1PTl9TRVJWSUNFID0gUGF0aCgn
L2V0Yy9zeXN0ZW1kL3N5c3RlbS9oeTItdHJhZmZpYy1tb25pdG9yLnNlcnZpY2UnKQpNT05fVElN
RVIgPSBQYXRoKCcvZXRjL3N5c3RlbWQvc3lzdGVtL2h5Mi10cmFmZmljLW1vbml0b3IudGltZXIn
KQpUT0tFTiA9IFBhdGgoJy9ldGMvaHkyLXRyYWZmaWMtbW9uaXRvci9jbG91ZGZsYXJlX2FwaV90
b2tlbicpClNUQVRFX0RJUiA9IFBhdGgoJy92YXIvbGliL2h5Mi10cmFmZmljLW1vbml0b3InKQpN
QVJLRVIgPSBQYXRoKCcvZXRjL2h5c3RlcmlhLy5oeTItcjUtcmVhZHkuanNvbicpCkNPTVBMRVRF
ID0gUGF0aCgnL2V0Yy9oeXN0ZXJpYS8uaHkyLXI1LW1vbml0b3IuanNvbicpCkJBU0VfUlVMRVMg
PSBbJy1BIElOUFVUIC1tIHN0YXRlIC0tc3RhdGUgUkVMQVRFRCxFU1RBQkxJU0hFRCAtaiBBQ0NF
UFQnLCctQSBJTlBVVCAtcCBpY21wIC1qIEFDQ0VQVCcsJy1BIElOUFVUIC1pIGxvIC1qIEFDQ0VQ
VCcsJy1BIElOUFVUIC1wIHRjcCAtbSBzdGF0ZSAtLXN0YXRlIE5FVyAtbSB0Y3AgLS1kcG9ydCAy
MiAtaiBBQ0NFUFQnLCctQSBJTlBVVCAtaiBSRUpFQ1QgLS1yZWplY3Qtd2l0aCBpY21wLWhvc3Qt
cHJvaGliaXRlZCddClVEUF9SVUxFID0gJy1BIElOUFVUIC1wIHVkcCAtbSB1ZHAgLS1kcG9ydCA0
NDMgLWogQUNDRVBUJwpPTERfQUNMID0gWydyZWplY3QoMTI3LjAuMC4wLzgpJywncmVqZWN0KDEw
LjAuMC4wLzgpJywncmVqZWN0KDE3Mi4xNi4wLjAvMTIpJywncmVqZWN0KDE5Mi4xNjguMC4wLzE2
KScsJ3JlamVjdCgxNjkuMjU0LjAuMC8xNiknLCdyZWplY3QoMC4wLjAuMC84KScsJ3JlamVjdCg6
OjEpJywncmVqZWN0KGZjMDA6Oi83KScsJ3JlamVjdChmZTgwOjovMTApJywnZGlyZWN0KGFsbCkn
XQpBQ0wgPSBPTERfQUNMWzotMV0gKyBbJ3JlamVjdChsb2NhbGhvc3QpJywncmVqZWN0KG1ldGFk
YXRhLmdvb2dsZS5pbnRlcm5hbCknLCdkaXJlY3QoYWxsKSddClNUQVRJQyA9IHsndHlwZSc6J3N0
cmluZycsJ3N0cmluZyc6eydjb250ZW50JzonTm90IEZvdW5kJywnc3RhdHVzQ29kZSc6NDA0fX0K
TE9HID0gTm9uZQpTVEFHRSA9ICdpbml0aWFsJwoKZGVmIGZhaWwobXNnKTogcmFpc2UgUnVudGlt
ZUVycm9yKG1zZykKZGVmIHJlY29yZChldmVudCwgZGV0YWlsPScnKToKICAgIHByaW50KGYnW3tT
VEFHRX1dIHtldmVudH0ge2RldGFpbH0nLCBmbHVzaD1UcnVlKQogICAgaWYgTE9HOgogICAgICAg
IHdpdGggKExPRy8nZXZlbnRzLmpzb25sJykub3BlbignYScsZW5jb2Rpbmc9J3V0ZjgnKSBhcyBm
OgogICAgICAgICAgICBmLndyaXRlKGpzb24uZHVtcHMoeyd1dGMnOmR0LmRhdGV0aW1lLm5vdyhk
dC50aW1lem9uZS51dGMpLmlzb2Zvcm1hdCgpLCdzdGFnZSc6U1RBR0UsJ2V2ZW50JzpldmVudCwn
ZGV0YWlsJzpkZXRhaWx9LGVuc3VyZV9hc2NpaT1GYWxzZSkrJ1xuJykKZGVmIHN0YWdlKG5hbWUp
OgogICAgZ2xvYmFsIFNUQUdFCiAgICBTVEFHRT1uYW1lOyByZWNvcmQoJ1NUQVJUJykKZGVmIGNt
ZCgqYXJncywgdGltZW91dD0zMCwgY2hlY2s9VHJ1ZSwgaW5wdXQ9Tm9uZSk6CiAgICAjIE5ldmVy
IGxvZyBhcmd1bWVudHMvb3V0cHV0IGJ5IGRlZmF1bHQ6IGNlcnQgY29uZmlnIGFuZCBjcmVkZW50
aWFscyBhcmUgcHJpdmF0ZS4KICAgIHA9c3VicHJvY2Vzcy5ydW4oW3N0cihhKSBmb3IgYSBpbiBh
cmdzXSxpbnB1dD1pbnB1dCxjYXB0dXJlX291dHB1dD1UcnVlLHRleHQ9VHJ1ZSx0aW1lb3V0PXRp
bWVvdXQpCiAgICBpZiBjaGVjayBhbmQgcC5yZXR1cm5jb2RlOiBmYWlsKGYne1BhdGgoc3RyKGFy
Z3NbMF0pKS5uYW1lfSBmYWlsZWQgcmM9e3AucmV0dXJuY29kZX07IHN0YWdlPXtTVEFHRX0nKQog
ICAgcmV0dXJuIHAKZGVmIG91dCgqYXJncywqKmt3KTogcmV0dXJuIGNtZCgqYXJncywqKmt3KS5z
dGRvdXQuc3RyaXAoKQpkZWYgYWN0aXZlKHMpOiByZXR1cm4gY21kKCdzeXN0ZW1jdGwnLCdpcy1h
Y3RpdmUnLCctLXF1aWV0JyxzLGNoZWNrPUZhbHNlKS5yZXR1cm5jb2RlPT0wCmRlZiBlbmFibGVk
KHMpOiByZXR1cm4gY21kKCdzeXN0ZW1jdGwnLCdpcy1lbmFibGVkJywnLS1xdWlldCcscyxjaGVj
az1GYWxzZSkucmV0dXJuY29kZT09MApkZWYgcmVndWxhcihwKTogcmV0dXJuIHAuaXNfZmlsZSgp
IGFuZCBub3QgcC5pc19zeW1saW5rKCkKZGVmIHByaXZhdGVfZGlyKHAsIG1vZGU9MG83MDApOgog
ICAgaWYgcC5pc19zeW1saW5rKCk6IGZhaWwoZidVbnNhZmUgc3ltbGluazoge3B9JykKICAgIHAu
bWtkaXIocGFyZW50cz1UcnVlLGV4aXN0X29rPVRydWUsbW9kZT1tb2RlKQogICAgcz1wLnN0YXQo
KQogICAgaWYgbm90IHAuaXNfZGlyKCkgb3Igcy5zdF91aWQhPTAgb3Igc3RhdC5TX0lNT0RFKHMu
c3RfbW9kZSkhPW1vZGU6IGZhaWwoZidVbnNhZmUgZGlyZWN0b3J5IG93bmVyL21vZGU6IHtwfScp
CmRlZiBhdG9taWMocCwgZGF0YSwgbW9kZT0wbzYwMCwgZ2lkPTApOgogICAgaWYgcC5pc19zeW1s
aW5rKCkgb3IgKHAuZXhpc3RzKCkgYW5kIG5vdCByZWd1bGFyKHApKTogZmFpbChmJ1Vuc2FmZSBm
aWxlOiB7cH0nKQogICAgaWYgaXNpbnN0YW5jZShkYXRhLHN0cik6IGRhdGE9ZGF0YS5lbmNvZGUo
KQogICAgZmQsdG1wPXRlbXBmaWxlLm1rc3RlbXAocHJlZml4PScuJytwLm5hbWUrJy4nLGRpcj1w
LnBhcmVudCkKICAgIHRyeToKICAgICAgICB3aXRoIG9zLmZkb3BlbihmZCwnd2InKSBhcyBmOgog
ICAgICAgICAgICBvcy5mY2htb2QoZi5maWxlbm8oKSxtb2RlKTsgb3MuZmNob3duKGYuZmlsZW5v
KCksMCxnaWQpOyBmLndyaXRlKGRhdGEpOyBmLmZsdXNoKCk7IG9zLmZzeW5jKGYuZmlsZW5vKCkp
CiAgICAgICAgb3MucmVwbGFjZSh0bXAscCkKICAgICAgICBkZD1vcy5vcGVuKHAucGFyZW50LG9z
Lk9fRElSRUNUT1JZKTsgb3MuZnN5bmMoZGQpOyBvcy5jbG9zZShkZCkKICAgIGZpbmFsbHk6CiAg
ICAgICAgaWYgb3MucGF0aC5leGlzdHModG1wKTogb3MudW5saW5rKHRtcCkKZGVmIHNoYShwKTog
cmV0dXJuIGhhc2hsaWIuc2hhMjU2KHAucmVhZF9ieXRlcygpKS5oZXhkaWdlc3QoKQpkZWYganJl
YWQocCk6CiAgICBpZiBub3QgcmVndWxhcihwKSBvciBwLnN0YXQoKS5zdF91aWQhPTAgb3Igc3Rh
dC5TX0lNT0RFKHAuc3RhdCgpLnN0X21vZGUpIT0wbzYwMDogZmFpbChmJ1Vuc2FmZSBzdGF0ZSBm
aWxlIHtwfScpCiAgICByZXR1cm4ganNvbi5sb2FkcyhwLnJlYWRfdGV4dCgpKQpkZWYgandyaXRl
KHAsZCk6IGF0b21pYyhwLGpzb24uZHVtcHMoZCxlbnN1cmVfYXNjaWk9RmFsc2UsaW5kZW50PTIp
KydcbicpCmRlZiBtZXRhKHBhdGgpOgogICAgaWYgUFJPRklMRT09J2djcCc6IHVybD0naHR0cDov
L21ldGFkYXRhLmdvb2dsZS5pbnRlcm5hbC9jb21wdXRlTWV0YWRhdGEvdjEvJytwYXRoOyBoZWFk
ZXI9J01ldGFkYXRhLUZsYXZvcjogR29vZ2xlJwogICAgZWxzZTogdXJsPSdodHRwOi8vMTY5LjI1
NC4xNjkuMjU0L29wYy92Mi8nK3BhdGg7IGhlYWRlcj0nQXV0aG9yaXphdGlvbjogQmVhcmVyIE9y
YWNsZScKICAgIHJldHVybiBvdXQoJ2N1cmwnLCctLW5vcHJveHknLCcqJywnLWZzUycsJy0tY29u
bmVjdC10aW1lb3V0JywnMicsJy0tbWF4LXRpbWUnLCc1JywnLUgnLGhlYWRlcix1cmwsdGltZW91
dD03KQpkZWYgaWRlbnRpdHkoYSk6CiAgICBzdGFnZSgnaWRlbnRpdHknKQogICAgb3NyPWRpY3Qo
eC5zcGxpdCgnPScsMSkgZm9yIHggaW4gUGF0aCgnL2V0Yy9vcy1yZWxlYXNlJykucmVhZF90ZXh0
KCkuc3BsaXRsaW5lcygpIGlmICc9JyBpbiB4IGFuZCBub3QgeC5zdGFydHN3aXRoKCcjJykpCiAg
ICBvc2lkPW9zci5nZXQoJ0lEJywnJykuc3RyaXAoJyInKTsgdmVyPW9zci5nZXQoJ1ZFUlNJT05f
SUQnLCcnKS5zdHJpcCgnIicpOyBhcmNoPW9zLnVuYW1lKCkubWFjaGluZQogICAgaWYgUFJPRklM
RT09J29jaSc6CiAgICAgICAgaWYgKG9zaWQsdmVyLGFyY2gpIT0oJ3VidW50dScsJzI0LjA0Jywn
YWFyY2g2NCcpOiBmYWlsKCdPQ0kgc3VwcG9ydGVkIGJhc2VsaW5lOiBVYnVudHUgMjQuMDQgQVJN
NjQgb25seScpCiAgICAgICAgaW5zdD1qc29uLmxvYWRzKG1ldGEoJ2luc3RhbmNlLycpKTsgdm5p
Y3M9anNvbi5sb2FkcyhtZXRhKCd2bmljcy8nKSk7IHByaW1hcnk9W3YgZm9yIHYgaW4gdm5pY3Mg
aWYgdi5nZXQoJ25pY0luZGV4Jyk9PTBdCiAgICAgICAgaWYgbm90IHByaW1hcnkgYW5kIGxlbih2
bmljcyk9PTE6IHByaW1hcnk9dm5pY3MKICAgICAgICBpZiBsZW4ocHJpbWFyeSkhPTEgb3IgbGVu
KHZuaWNzKSE9MTogZmFpbCgnT0NJIG11bHRpLVZOSUMgdW5zdXBwb3J0ZWQnKQogICAgICAgIHJl
Z2lvbj1pbnN0LmdldCgnY2Fub25pY2FsUmVnaW9uTmFtZScpIG9yIChpbnN0LmdldCgncmVnaW9u
SW5mbycpIG9yIHt9KS5nZXQoJ3JlZ2lvbklkZW50aWZpZXInKQogICAgICAgIGlmIHJlZ2lvbiE9
J2FwLXRva3lvLTEnOiBmYWlsKCdPQ0kgc3VwcG9ydGVkIHJlZ2lvbjogYXAtdG9reW8tMScpCiAg
ICAgICAgaWRlbnQ9eydpZCc6aW5zdFsnaWQnXSwncmVnaW9uJzpyZWdpb24sJ3ByaXZhdGVfaXAn
OnByaW1hcnlbMF1bJ3ByaXZhdGVJcCddLCdwdWJsaWNfaXAnOmEuZXhwZWN0ZWRfaXAsJ25hbWUn
Omluc3QuZ2V0KCdkaXNwbGF5TmFtZScsJycpfQogICAgICAgICMgT0NJIElNRFMgY2Fubm90IGlu
ZGVwZW5kZW50bHkgdmVyaWZ5IHB1YmxpYyBOQVQgSVAuCiAgICBlbHNlOgogICAgICAgIGlmIChv
c2lkLHZlcikgbm90IGluIHsoJ2RlYmlhbicsJzEzJyksKCdkZWJpYW4nLCcxMicpLCgndWJ1bnR1
JywnMjQuMDQnKSwoJ3VidW50dScsJzIyLjA0Jyl9IG9yIGFyY2ggbm90IGluIHsnYWFyY2g2NCcs
J3g4Nl82NCd9OiBmYWlsKCdHQ1AgT1MvYXJjaCBub3Qgc3VwcG9ydGVkJykKICAgICAgICBuaWM9
bWV0YSgnaW5zdGFuY2UvbmV0d29yay1pbnRlcmZhY2VzLycpLnNwbGl0bGluZXMoKQogICAgICAg
IGlmIG5pYyE9WycwLyddOiBmYWlsKCdHQ1AgbXVsdGlwbGUgTklDcyBvciB1bnN1cHBvcnRlZCBt
ZXRhZGF0YSBkaXJlY3RvcnkgbGlzdGluZycpCiAgICAgICAgaWRlbnQ9eydpZCc6bWV0YSgnaW5z
dGFuY2UvaWQnKSwncmVnaW9uJzptZXRhKCdpbnN0YW5jZS96b25lJykuc3BsaXQoJy8nKVstMV0s
J3Byb2plY3QnOm1ldGEoJ3Byb2plY3QvcHJvamVjdC1pZCcpLCduYW1lJzptZXRhKCdpbnN0YW5j
ZS9uYW1lJyksJ3ByaXZhdGVfaXAnOm1ldGEoJ2luc3RhbmNlL25ldHdvcmstaW50ZXJmYWNlcy8w
L2lwJyksJ3B1YmxpY19pcCc6bWV0YSgnaW5zdGFuY2UvbmV0d29yay1pbnRlcmZhY2VzLzAvYWNj
ZXNzLWNvbmZpZ3MvMC9leHRlcm5hbC1pcCcpfQogICAgICAgIGlmIGEuZXhwZWN0ZWRfaXAgYW5k
IGlkZW50WydwdWJsaWNfaXAnXSE9YS5leHBlY3RlZF9pcDogZmFpbCgnR0NQIHB1YmxpYyBJUCBt
aXNtYXRjaCcpCiAgICBpZiBhLmluc3RhbmNlX2lkIGFuZCBpZGVudFsnaWQnXSE9YS5pbnN0YW5j
ZV9pZDogZmFpbCgnSW5zdGFuY2UgSUQgbWlzbWF0Y2gnKQogICAgaWYgbm90IGlkZW50WydpZCdd
IG9yIG5vdCByZS5mdWxsbWF0Y2gocidbQS1aYS16MC05Xy4tXSsnLGlkZW50WydpZCddKTogZmFp
bCgnTWlzc2luZy9pbnZhbGlkIGluc3RhbmNlIElEJykKICAgIGlmIGlkZW50WydwdWJsaWNfaXAn
XSBhbmQgbm90IChpcGFkZHJlc3MuaXBfYWRkcmVzcyhpZGVudFsncHVibGljX2lwJ10pLnZlcnNp
b249PTQgYW5kIGlwYWRkcmVzcy5pcF9hZGRyZXNzKGlkZW50WydwdWJsaWNfaXAnXSkuaXNfZ2xv
YmFsKTogZmFpbCgnUHVibGljIGFkZHJlc3MgbXVzdCBiZSBnbG9iYWxseSByb3V0YWJsZSBJUHY0
JykKICAgIHJvdXRlcz1qc29uLmxvYWRzKG91dCgnaXAnLCctaicsJy00Jywncm91dGUnLCdzaG93
JywnZGVmYXVsdCcpKTsgZGV2cz17ci5nZXQoJ2RldicpIGZvciByIGluIHJvdXRlc30KICAgIGlm
IGxlbihkZXZzKSE9MTogZmFpbCgnRGVmYXVsdCByb3V0ZSBhbWJpZ3VvdXMnKQogICAgZGV2PWRl
dnMucG9wKCkKICAgIGlmIG5vdCBkZXYgb3Igbm90IHJlLmZ1bGxtYXRjaChyJ1tBLVphLXowLTlf
Li1dKycsZGV2KSBvciBub3QgUGF0aCgnL3N5cy9jbGFzcy9uZXQnLGRldiwnZGV2aWNlJykuZXhp
c3RzKCk6IGZhaWwoJ05vIHVuaXF1ZSBwaHlzaWNhbC9kZWZhdWx0IGludGVyZmFjZScpCiAgICBp
cHM9anNvbi5sb2FkcyhvdXQoJ2lwJywnLWonLCctNCcsJ2FkZHInLCdzaG93JywnZGV2JyxkZXYp
KTsgYWRkcnM9e3ZbJ2xvY2FsJ10gZm9yIGkgaW4gaXBzIGZvciB2IGluIGkuZ2V0KCdhZGRyX2lu
Zm8nLFtdKX0KICAgIGlmIGlkZW50Wydwcml2YXRlX2lwJ10gbm90IGluIGFkZHJzOiBmYWlsKCdE
ZWZhdWx0IE5JQyBkb2VzIG5vdCBtYXRjaCBtZXRhZGF0YSBwcml2YXRlIElQJykKICAgIGlkZW50
LnVwZGF0ZShpZmFjZT1kZXYsb3M9Zid7b3NpZH0ge3Zlcn0nLGFyY2g9YXJjaCkKICAgIGlmIG91
dCgndGltZWRhdGVjdGwnLCdzaG93JywnLXAnLCdUaW1lem9uZScsJy0tdmFsdWUnKSBub3QgaW4g
eydVVEMnLCdFdGMvVVRDJ306IGZhaWwoJ1VUQyByZXF1aXJlZCBmb3IgcmVwb3J0IGRhdGUgYm91
bmRhcmllczsgdGltZXpvbmUgd2lsbCBub3QgYmUgbW9kaWZpZWQnKQogICAgaWYgbm90IGFjdGl2
ZSgnc3NoLnNlcnZpY2UnKTogZmFpbCgnU1NIIHNlcnZpY2Ugbm90IGFjdGl2ZTsgZG8gbm90IGNo
YW5nZSBzZXJ2ZXInKQogICAgcmVjb3JkKCdJREVOVElUWScsanNvbi5kdW1wcyhpZGVudCxlbnN1
cmVfYXNjaWk9RmFsc2UpKQogICAgcmV0dXJuIGlkZW50CgpkZWYgYXB0KCpwYWNrYWdlcyk6CiAg
ICBzdGFnZSgnZGVwZW5kZW5jaWVzJyk7IHJlY29yZCgnSU5TVEFMTCcsJyAnLmpvaW4ocGFja2Fn
ZXMpKQogICAgY21kKCdhcHQtZ2V0JywndXBkYXRlJyx0aW1lb3V0PTMwMCkKICAgIHBsYW49b3V0
KCdhcHQtZ2V0JywnLXMnLCdpbnN0YWxsJywnLS1uby1pbnN0YWxsLXJlY29tbWVuZHMnLCpwYWNr
YWdlcyx0aW1lb3V0PTYwKQogICAgaWYgcmUuc2VhcmNoKHInXlJlbXYgJyxwbGFuLHJlLk0pIG9y
IHJlLnNlYXJjaChyJ15JbnN0IFxTKyBcWycscGxhbixyZS5NKTpmYWlsKCdEZXBlbmRlbmN5IHRy
YW5zYWN0aW9uIHdvdWxkIHJlbW92ZSBvciB1cGdyYWRlIGluc3RhbGxlZCBwYWNrYWdlczsgc3Rv
cCcpCiAgICBjbWQoJ2FwdC1nZXQnLCdpbnN0YWxsJywnLXknLCctLW5vLWluc3RhbGwtcmVjb21t
ZW5kcycsJy0tbm8tcmVtb3ZlJywnLS1uby11cGdyYWRlJywqcGFja2FnZXMsdGltZW91dD02MDAp
CgpkZWYgaW5wdXRfdmFyaWFudChydWxlcyk6CiAgICByZXR1cm4gcnVsZXMgaW4gW0JBU0VfUlVM
RVMsQkFTRV9SVUxFU1s6LTFdK1tVRFBfUlVMRSxCQVNFX1JVTEVTWy0xXV0sW1VEUF9SVUxFXStC
QVNFX1JVTEVTXQpkZWYgcGVyc2lzdGVkX3BhdGNoKGRhdGEpOgogICAgdGV4dD1kYXRhLmRlY29k
ZSgpOyBsaW5lcz10ZXh0LnNwbGl0bGluZXMoa2VlcGVuZHM9VHJ1ZSkKICAgIGlmIG5vdCBhbnko
eC5zdGFydHN3aXRoKCc6SU5QVVQgQUNDRVBUICcpIGZvciB4IGluIGxpbmVzKTogZmFpbCgnVW5l
eHBlY3RlZCBwZXJzaXN0ZW50IElOUFVUIHBvbGljeScpCiAgICBydWxlcz1beC5yc3RyaXAoJ1xy
XG4nKSBmb3IgeCBpbiBsaW5lcyBpZiB4LnN0YXJ0c3dpdGgoJy1BIElOUFVUICcpXQogICAgaWYg
bm90IGlucHV0X3ZhcmlhbnQocnVsZXMpOiBmYWlsKCdVbnJlY29nbml6ZWQgT0NJIHBlcnNpc3Rl
bnQgSU5QVVQgcnVsZXMnKQogICAgaWYgVURQX1JVTEUgaW4gcnVsZXM6IHJldHVybiBkYXRhCiAg
ICBpZHg9bmV4dChpIGZvciBpLHggaW4gZW51bWVyYXRlKGxpbmVzKSBpZiB4LnJzdHJpcCgnXHJc
bicpPT1CQVNFX1JVTEVTWy0xXSk7IGxpbmVzLmluc2VydChpZHgsVURQX1JVTEUrJ1xuJyk7IHJl
dHVybiAnJy5qb2luKGxpbmVzKS5lbmNvZGUoKQpkZWYgZmlyZXdhbGxfcHJlcGFyZSgpOgogICAg
c3RhZ2UoJ2hvc3RfZmlyZXdhbGwnKQogICAgIyBObyBHQ1AgaG9zdCBvciBjbG91ZCBydWxlIHdy
aXRlcy4gRnJlc2ggR0NQIHJlcXVpcmVzIHNpbXBsZSBvcGVuIElOUFVULgogICAgaWYgc2h1dGls
LndoaWNoKCd1ZncnKSBhbmQgJ1N0YXR1czogYWN0aXZlJyBpbiBvdXQoJ3VmdycsJ3N0YXR1cycp
OiBmYWlsKCdBY3RpdmUgVUZXOyByZXZpZXcgbWFudWFsbHknKQogICAgaWYgc2h1dGlsLndoaWNo
KCduZnQnKToKICAgICAgICBjaGFpbnM9W3hbJ2NoYWluJ10gZm9yIHggaW4ganNvbi5sb2Fkcyhv
dXQoJ25mdCcsJy1qJywnbGlzdCcsJ3J1bGVzZXQnKSlbJ25mdGFibGVzJ10gaWYgJ2NoYWluJyBp
biB4IGFuZCB4WydjaGFpbiddLmdldCgnaG9vaycpPT0naW5wdXQnXQogICAgICAgIGlmIGFueSgo
Yy5nZXQoJ2ZhbWlseScpLGMuZ2V0KCd0YWJsZScpLGMuZ2V0KCduYW1lJykpIG5vdCBpbiB7KCdp
cCcsJ2ZpbHRlcicsJ0lOUFVUJyksKCdpcDYnLCdmaWx0ZXInLCdJTlBVVCcpfSBmb3IgYyBpbiBj
aGFpbnMpOiBmYWlsKCdVbmV4cGVjdGVkIGluZGVwZW5kZW50bHkgbWFuYWdlZCBJTlBVVCBjaGFp
bicpCiAgICBpZiBQUk9GSUxFPT0nZ2NwJzoKICAgICAgICBpZiBzaHV0aWwud2hpY2goJ2lwdGFi
bGVzJykgYW5kIG91dCgnaXB0YWJsZXMnLCctUycsJ0lOUFVUJykhPSctUCBJTlBVVCBBQ0NFUFQn
OiBmYWlsKCdOb250cml2aWFsIEdDUCBob3N0IElOUFVUOyByZXZpZXcgVURQNDQzIG1hbnVhbGx5
LCBubyBydWxlIGNoYW5nZScpCiAgICAgICAgcmV0dXJuIE5vbmUKICAgIHA9UGF0aCgnL2V0Yy9p
cHRhYmxlcy9ydWxlcy52NCcpCiAgICBpZiBub3QgcmVndWxhcihwKSBvciBub3QgZW5hYmxlZCgn
bmV0ZmlsdGVyLXBlcnNpc3RlbnQuc2VydmljZScpOiBmYWlsKCdPQ0kgcGVyc2lzdGVudCBmaXJl
d2FsbCB1bmF2YWlsYWJsZTsgbm8gd3JpdGVzJykKICAgIHJ1bnRpbWU9b3V0KCdpcHRhYmxlcycs
Jy1TJywnSU5QVVQnKS5zcGxpdGxpbmVzKCkKICAgIGlmIG5vdCBydW50aW1lIG9yIHJ1bnRpbWVb
MF0hPSctUCBJTlBVVCBBQ0NFUFQnIG9yIG5vdCBpbnB1dF92YXJpYW50KHJ1bnRpbWVbMTpdKTog
ZmFpbCgnVW5yZWNvZ25pemVkIE9DSSBydW50aW1lIElOUFVUIHJ1bGVzJykKICAgIG9sZD1wLnJl
YWRfYnl0ZXMoKTsgbmV3PXBlcnNpc3RlZF9wYXRjaChvbGQpOyBzdD1wLnN0YXQoKTsgbW9kZT1z
dGF0LlNfSU1PREUoc3Quc3RfbW9kZSkKICAgIGNtZCgnaXB0YWJsZXMtcmVzdG9yZScsJy0tdGVz
dCcsaW5wdXQ9bmV3LmRlY29kZSgpKQogICAgYXRvbWljKExPRy8ncnVsZXMudjQuYmVmb3JlJyxv
bGQpCiAgICByZWNvcmQoJ0JBQ0tVUCcsc3RyKExPRy8ncnVsZXMudjQuYmVmb3JlJykpCiAgICBy
ZXR1cm4geydwJzpwLCdvbGQnOm9sZCwnbmV3JzpuZXcsJ21vZGUnOm1vZGUsJ2dpZCc6c3Quc3Rf
Z2lkLCdydW50aW1lX2FkZGVkJzpGYWxzZSwnZmlsZV9jaGFuZ2VkJzpGYWxzZSwncnVudGltZV9v
cmlnaW5hbCc6cnVudGltZX0KZGVmIGZpcmV3YWxsX2FwcGx5KGYpOgogICAgaWYgZiBpcyBOb25l
OnJldHVybgogICAgcD1mWydwJ10KICAgIGlmIHAucmVhZF9ieXRlcygpIT1mWydvbGQnXSBvciBv
dXQoJ2lwdGFibGVzJywnLVMnLCdJTlBVVCcpLnNwbGl0bGluZXMoKSE9ZlsncnVudGltZV9vcmln
aW5hbCddOiBmYWlsKCdGaXJld2FsbCBjaGFuZ2VkIGNvbmN1cnJlbnRseScpCiAgICBpZiBmWydu
ZXcnXSE9Zlsnb2xkJ106IGF0b21pYyhwLGZbJ25ldyddLGZbJ21vZGUnXSxmWydnaWQnXSk7IGZb
J2ZpbGVfY2hhbmdlZCddPVRydWUKICAgIGlmIFVEUF9SVUxFIG5vdCBpbiBmWydydW50aW1lX29y
aWdpbmFsJ106CiAgICAgICAgY21kKCdpcHRhYmxlcycsJy13JywnNScsJy1JJywnSU5QVVQnLCc1
JywnLXAnLCd1ZHAnLCctLWRwb3J0JywnNDQzJywnLWonLCdBQ0NFUFQnKTsgZlsncnVudGltZV9h
ZGRlZCddPVRydWUKICAgIGNtZCgnaXB0YWJsZXMnLCctQycsJ0lOUFVUJywnLXAnLCd1ZHAnLCct
LWRwb3J0JywnNDQzJywnLWonLCdBQ0NFUFQnKQogICAgaWYgcC5yZWFkX2J5dGVzKCkhPWZbJ25l
dyddOiBmYWlsKCdQZXJzaXN0ZW50IGZpcmV3YWxsIHJlYWRiYWNrIG1pc21hdGNoJykKICAgIHJl
Y29yZCgnUEFTUycsJ09DSSBVRFA0NDMgb25seTsgcmVtYWluaW5nIGZpbGUgYnl0ZXMgcHJlc2Vy
dmVkJykKZGVmIGZpcmV3YWxsX3JvbGxiYWNrKGYpOgogICAgaWYgbm90IGY6cmV0dXJuCiAgICB0
cnk6CiAgICAgICAgaWYgZlsncnVudGltZV9hZGRlZCddOgogICAgICAgICAgICBleHBlY3RlZD1m
WydydW50aW1lX29yaWdpbmFsJ11bOi0xXStbVURQX1JVTEUsZlsncnVudGltZV9vcmlnaW5hbCdd
Wy0xXV0KICAgICAgICAgICAgaWYgb3V0KCdpcHRhYmxlcycsJy1TJywnSU5QVVQnKS5zcGxpdGxp
bmVzKCkhPWV4cGVjdGVkOiBmYWlsKCdSdW50aW1lIGZpcmV3YWxsIGNoYW5nZWQgY29uY3VycmVu
dGx5OyByZXZpZXcgbWFudWFsbHknKQogICAgICAgICAgICBjbWQoJ2lwdGFibGVzJywnLXcnLCc1
JywnLUQnLCdJTlBVVCcsJy1wJywndWRwJywnLS1kcG9ydCcsJzQ0MycsJy1qJywnQUNDRVBUJykK
ICAgICAgICBpZiBmWydmaWxlX2NoYW5nZWQnXToKICAgICAgICAgICAgaWYgZlsncCddLnJlYWRf
Ynl0ZXMoKSE9ZlsnbmV3J106IGZhaWwoJ1BlcnNpc3RlbnQgZmlyZXdhbGwgY2hhbmdlZCBjb25j
dXJyZW50bHk7IHJldmlldyBtYW51YWxseScpCiAgICAgICAgICAgIGF0b21pYyhmWydwJ10sZlsn
b2xkJ10sZlsnbW9kZSddLGZbJ2dpZCddKQogICAgICAgIHJlY29yZCgnUk9MTEJBQ0tfUEFTUycs
J293bmVkIFVEUCBydWxlIG9ubHknKQogICAgZXhjZXB0IEV4Y2VwdGlvbiBhcyBlOiByZWNvcmQo
J1JPTExCQUNLX0ZBSUxFRCcsc3RyKGUpKQoKZGVmIGxvYWRfeWFtbChwYXRoKToKICAgIGltcG9y
dCB5YW1sCiAgICBjbGFzcyBVbmlxdWVMb2FkZXIoeWFtbC5TYWZlTG9hZGVyKTogcGFzcwogICAg
ZGVmIG1hcHBpbmcobG9hZGVyLG5vZGUsZGVlcD1GYWxzZSk6CiAgICAgICAgcGFpcnM9bG9hZGVy
LmNvbnN0cnVjdF9wYWlycyhub2RlLGRlZXA9ZGVlcCk7IGQ9e30KICAgICAgICBmb3Igayx2IGlu
IHBhaXJzOgogICAgICAgICAgICBpZiBrIGluIGQ6IGZhaWwoJ0R1cGxpY2F0ZSBZQU1MIG1hcHBp
bmcga2V5JykKICAgICAgICAgICAgZFtrXT12CiAgICAgICAgcmV0dXJuIGQKICAgIFVuaXF1ZUxv
YWRlci5hZGRfY29uc3RydWN0b3IoeWFtbC5yZXNvbHZlci5CYXNlUmVzb2x2ZXIuREVGQVVMVF9N
QVBQSU5HX1RBRyxtYXBwaW5nKQogICAgcmV0dXJuIHlhbWwubG9hZChwYXRoLnJlYWRfdGV4dCgp
LExvYWRlcj1VbmlxdWVMb2FkZXIpCmRlZiBkdW1wX3lhbWwob2JqKToKICAgIGltcG9ydCB5YW1s
CiAgICByZXR1cm4geWFtbC5zYWZlX2R1bXAob2JqLHNvcnRfa2V5cz1GYWxzZSxhbGxvd191bmlj
b2RlPVRydWUpCmRlZiByZXBhaXJfY29uZmlnKG9iaik6CiAgICBhbGxvd2VkPXsnbGlzdGVuJywn
dGxzJywnYXV0aCcsJ2Nvbmdlc3Rpb24nLCdtYXNxdWVyYWRlJywnYWNsJywncXVpYycsJ2JhbmR3
aWR0aCcsJ2lnbm9yZUNsaWVudEJhbmR3aWR0aCcsJ2Rpc2FibGVVRFAnfQogICAgaWYgbm90IGlz
aW5zdGFuY2Uob2JqLGRpY3QpIG9yIHNldChvYmopLWFsbG93ZWQ6IGZhaWwoJ1Vua25vd24vY3Vz
dG9tIEhZMiBjb25maWc7IG5vIGJsaW5kIEFDTCBvciByb3V0aW5nIGNoYW5nZScpCiAgICBpZiBv
YmouZ2V0KCdsaXN0ZW4nKSBub3QgaW4geycwLjAuMC4wOjQ0MycsJzo0NDMnfTogZmFpbCgnT25s
eSBleGlzdGluZyBVRFA0NDMgc3VwcG9ydGVkOyBwcmVzZXJ2ZSBvdGhlciBjb25maWd1cmF0aW9u
cyBtYW51YWxseScpCiAgICBpZiBub3QgaXNpbnN0YW5jZShvYmouZ2V0KCd0bHMnKSxkaWN0KSBv
ciBzZXQob2JqWyd0bHMnXSkteydjZXJ0Jywna2V5Jywnc25pR3VhcmQnfSBvciBvYmpbJ3Rscydd
LmdldCgnY2VydCcpIT0nL2V0Yy9oeXN0ZXJpYS9zZXJ2ZXIuY3J0JyBvciBvYmpbJ3RscyddLmdl
dCgna2V5JykhPScvZXRjL2h5c3RlcmlhL3NlcnZlci5rZXknOiBmYWlsKCdVbnJlY29nbml6ZWQg
VExTIGNvbmZpZywgbm90IG92ZXJ3cml0aW5nJykKICAgIGF1dGg9b2JqLmdldCgnYXV0aCcpCiAg
ICBpZiBub3QgaXNpbnN0YW5jZShhdXRoLGRpY3QpIG9yIHNldChhdXRoKSE9eyd0eXBlJywncGFz
c3dvcmQnfSBvciBhdXRoLmdldCgndHlwZScpIT0ncGFzc3dvcmQnIG9yIG5vdCBpc2luc3RhbmNl
KGF1dGguZ2V0KCdwYXNzd29yZCcpLHN0cikgb3Igbm90IGF1dGhbJ3Bhc3N3b3JkJ106IGZhaWwo
J09ubHkgc2ltcGxlIGV4aXN0aW5nIHBhc3N3b3JkIGF1dGggc3VwcG9ydGVkJykKICAgIGFjbD1v
YmouZ2V0KCdhY2wnKQogICAgaWYgYWNsIGlzIG5vdCBOb25lIGFuZCBhY2wgbm90IGluICh7J2lu
bGluZSc6T0xEX0FDTH0seydpbmxpbmUnOkFDTH0pOiBmYWlsKCdDdXN0b20gQUNMOiBwcmVzZXJ2
ZSBhbmQgcmV2aWV3IG1hbnVhbGx5JykKICAgIG1hc3E9b2JqLmdldCgnbWFzcXVlcmFkZScpCiAg
ICBpZiBtYXNxIGlzIG5vdCBOb25lIGFuZCAobm90IGlzaW5zdGFuY2UobWFzcSxkaWN0KSBvciBt
YXNxLmdldCgndHlwZScpIG5vdCBpbiB7J3Byb3h5Jywnc3RyaW5nJ30gb3Igc2V0KG1hc3EpLXsn
dHlwZScsJ3Byb3h5Jywnc3RyaW5nJ30pOiBmYWlsKCdDdXN0b20gbWFzcXVlcmFkZTogcHJlc2Vy
dmUgYW5kIHJldmlldyBtYW51YWxseScpCiAgICBpZiBtYXNxIGFuZCBtYXNxLmdldCgndHlwZScp
PT0nc3RyaW5nJyBhbmQgbWFzcSE9U1RBVElDOiBmYWlsKCdDdXN0b20gc3RhdGljIHJlc3BvbnNl
OiByZXZpZXcgYmVmb3JlIHJlcGxhY2luZycpCiAgICBpZiBtYXNxIGFuZCBtYXNxLmdldCgndHlw
ZScpPT0ncHJveHknIGFuZCAncHJveHknIG5vdCBpbiBtYXNxOiBmYWlsKCdNYWxmb3JtZWQgcHJv
eHkgbWFzcXVlcmFkZScpCiAgICByZXN1bHQ9ZGljdChvYmopOyByZXN1bHRbJ21hc3F1ZXJhZGUn
XT1TVEFUSUM7IHJlc3VsdFsnYWNsJ109eydpbmxpbmUnOkFDTH0KICAgIHJldHVybiByZXN1bHQK
CmRlZiBzZXJ2aWNlX2dyb3VwKCk6CiAgICBpbXBvcnQgcHdkCiAgICBpZiBub3QgQklOLmlzX2Zp
bGUoKSBvciBCSU4uaXNfc3ltbGluaygpOiBmYWlsKCdPZmZpY2lhbCBiaW5hcnkgbWlzc2luZy91
bmV4cGVjdGVkIHN5bWxpbmsnKQogICAgdj1vdXQoQklOLCd2ZXJzaW9uJyk7CiAgICBpZiBub3Qg
cmUuc2VhcmNoKHInKD88IVtcZC5dKXY/MlwuMTRcLjAoPyFbXGQuXSknLHYpOiBmYWlsKCdVbnN1
cHBvcnRlZCBIWTIgdmVyc2lvbjsgbm8gYXV0b21hdGljIHVwZ3JhZGUnKQogICAgdT1vdXQoJ3N5
c3RlbWN0bCcsJ3Nob3cnLCctcCcsJ1VzZXInLCctLXZhbHVlJyxTRVJWSUNFKQogICAgaWYgdSE9
J2h5c3RlcmlhJyBvciBvdXQoJ3N5c3RlbWN0bCcsJ3Nob3cnLCctcCcsJ0dyb3VwJywnLS12YWx1
ZScsU0VSVklDRSkgbm90IGluIHsnJywnaHlzdGVyaWEnfSBvciBvdXQoJ3N5c3RlbWN0bCcsJ3No
b3cnLCctcCcsJ05vTmV3UHJpdmlsZWdlcycsJy0tdmFsdWUnLFNFUlZJQ0UpIT0neWVzJzogZmFp
bCgnVW5leHBlY3RlZCBIWTIgc2VydmljZSB1c2VyIG9yIGhhcmRlbmluZzsgcmV2aWV3IG1hbnVh
bGx5JykKICAgIGV4ZWNzdGFydD1vdXQoJ3N5c3RlbWN0bCcsJ3Nob3cnLCctcCcsJ0V4ZWNTdGFy
dCcsJy0tdmFsdWUnLFNFUlZJQ0UpCiAgICBpZiAnL3Vzci9sb2NhbC9iaW4vaHlzdGVyaWEnIG5v
dCBpbiBleGVjc3RhcnQgb3IgJy9ldGMvaHlzdGVyaWEvY29uZmlnLnlhbWwnIG5vdCBpbiBleGVj
c3RhcnQ6IGZhaWwoJ1Vua25vd24gc2VydmljZSBjb21tYW5kL2NvbmZpZyBwYXRoJykKICAgIGdp
ZD1wd2QuZ2V0cHduYW0odSkucHdfZ2lkCiAgICBpZiBnaWQ9PTA6IGZhaWwoJ1NlcnZpY2UgaGFz
IHJvb3QgcHJpbWFyeSBncm91cCcpCiAgICByZXR1cm4gZ2lkCgpkZWYgdGxzX2lkZW50aXR5KGNl
cnQsa2V5LHB1YmxpYyk6CiAgICBmb3IgcCBpbiAoY2VydCxrZXkpOgogICAgICAgIGlmIG5vdCBy
ZWd1bGFyKHApIG9yIHAuc3RhdCgpLnN0X3VpZCE9MDogZmFpbCgnTWlzc2luZyBvciB1bnNhZmUg
Y2VydC9rZXkgb3duZXIvdHlwZScpCiAgICBwdWIxPW91dCgnb3BlbnNzbCcsJ3g1MDknLCctaW4n
LGNlcnQsJy1wdWJrZXknLCctbm9vdXQnKTsgcHViMj1vdXQoJ29wZW5zc2wnLCdwa2V5JywnLWlu
JyxrZXksJy1wdWJvdXQnKQogICAgaWYgcHViMSE9cHViMjogZmFpbCgnVExTIGNlcnQgYW5kIGtl
eSBkbyBub3QgbWF0Y2gnKQogICAgc2FuPW91dCgnb3BlbnNzbCcsJ3g1MDknLCctaW4nLGNlcnQs
Jy1ub291dCcsJy1leHQnLCdzdWJqZWN0QWx0TmFtZScpCiAgICBuYW1lcz1yZS5maW5kYWxsKHIn
RE5TOihbXixcc10rKScsc2FuKTsgaXBzPXJlLmZpbmRhbGwocidJUCBBZGRyZXNzOihbXixcc10r
KScsc2FuKQogICAgY2FuZGlkYXRlcz1bKG4sJy12ZXJpZnlfaG9zdG5hbWUnKSBmb3IgbiBpbiBu
YW1lcyBpZiByZS5mdWxsbWF0Y2gocidbQS1aYS16MC05Li1dKycsbikgYW5kICcqJyBub3QgaW4g
bl0KICAgIGlmIHB1YmxpYyBpbiBpcHM6IGNhbmRpZGF0ZXMuYXBwZW5kKChwdWJsaWMsJy12ZXJp
ZnlfaXAnKSkKICAgIGZvciBuYW1lLGZsYWcgaW4gY2FuZGlkYXRlczoKICAgICAgICBpZiBjbWQo
J29wZW5zc2wnLCd2ZXJpZnknLCctQ0FmaWxlJyxjZXJ0LGZsYWcsbmFtZSxjZXJ0LGNoZWNrPUZh
bHNlKS5yZXR1cm5jb2RlPT0wOiByZXR1cm4gbmFtZQogICAgZmFpbCgnQ2VydGlmaWNhdGUgU0FO
L3RydXN0IG1pc21hdGNoLCBleHBpcmVkLCBvciBwdWJsaWMgSVAgY2hhbmdlZDsgZG8gbm90IHJv
dGF0ZSBhdXRvbWF0aWNhbGx5JykKCmRlZiBhY2xfdGVzdChwYXRoLCBpZGVudCk6CiAgICBzdGFn
ZSgnYWNsX3Rlc3QnKQogICAgdGVzdHM9WygndGNwJywnMTY5LjI1NC4xNjkuMjU0OjgwJywncmVq
ZWN0JyksKCd0Y3AnLCcxMjcuMC4wLjE6MjInLCdyZWplY3QnKSwoJ3VkcCcsaWRlbnRbJ3ByaXZh
dGVfaXAnXSsnOjExMScsJ3JlamVjdCcpLCgndGNwJywnWzo6MV06MjInLCdyZWplY3QnKSwoJ3Rj
cCcsJ1tmZDIwOmNlOjoyNTRdOjgwJywncmVqZWN0JyksKCd0Y3AnLCcxLjEuMS4xOjQ0MycsJ2Rp
cmVjdCcpLCgndWRwJywnMS4xLjEuMTo0NDMnLCdkaXJlY3QnKV0KICAgIGlmIFBST0ZJTEU9PSdn
Y3AnOiB0ZXN0cy5hcHBlbmQoKCd0Y3AnLCdtZXRhZGF0YS5nb29nbGUuaW50ZXJuYWw6ODAnLCdy
ZWplY3QnKSkKICAgIGZvciBwcm90byxkc3QsZXhwZWN0ZWQgaW4gdGVzdHM6CiAgICAgICAgcD1j
bWQoJ3J1bnVzZXInLCctdScsJ2h5c3RlcmlhJywnLS0nLEJJTiwnYWNsJywndGVzdCcsJy1jJyxw
YXRoLCctLXByb3RvJyxwcm90byxkc3QsdGltZW91dD0xNSxjaGVjaz1GYWxzZSkKICAgICAgICBj
b21iaW5lZD1wLnN0ZG91dCsnXG4nK3Auc3RkZXJyCiAgICAgICAgaWYgcC5yZXR1cm5jb2RlIG9y
IG5vdCByZS5zZWFyY2gocideXHMqT3V0Ym91bmQ6XHMqJytleHBlY3RlZCtyJyg/OlxzfCQpJyxj
b21iaW5lZCxyZS5JfHJlLk0pOgogICAgICAgICAgICAjIFNhdmUgb25seSBzYW5pdGl6ZWQgT3V0
Ym91bmQvUnVsZSBkaWFnbm9zdGljLCBub3QgcmF3IGNvbmZpZyBvciBhdXRoLgogICAgICAgICAg
ICBkZXRhaWw9JzsgJy5qb2luKGxpbmUuc3RyaXAoKVs6MjAwXSBmb3IgbGluZSBpbiBjb21iaW5l
ZC5zcGxpdGxpbmVzKCkgaWYgcmUubWF0Y2gocideXHMqKE91dGJvdW5kfFJ1bGUpOicsbGluZSkp
CiAgICAgICAgICAgIGZhaWwoZidBQ0wgdGVzdCB7cHJvdG99IHtkc3R9IGZhaWxlZCByYz17cC5y
ZXR1cm5jb2RlfTsge2RldGFpbH0nKQogICAgICAgIHJlY29yZCgnUEFTUycsZid7cHJvdG99IHtk
c3R9IC0+IHtleHBlY3RlZH0nKQoKZGVmIGxpc3RlbmVyX29rKCk6CiAgICBwaWQ9b3V0KCdzeXN0
ZW1jdGwnLCdzaG93JywnLXAnLCdNYWluUElEJywnLS12YWx1ZScsU0VSVklDRSkKICAgIHJldHVy
biBhY3RpdmUoU0VSVklDRSkgYW5kIHBpZC5pc2RpZ2l0KCkgYW5kIGludChwaWQpPjAgYW5kIGYn
cGlkPXtwaWR9LCcgaW4gb3V0KCdzcycsJy1IJywnLWx1bnAnLCdzcG9ydCA9IDo0NDMnKQpkZWYg
bG9jYWxfdGVzdChvYmosbmFtZSxjZXJ0KToKICAgIHN0YWdlKCdsb2NhbF90bHNfYXV0aF9odHRw
cycpCiAgICB3aXRoIHRlbXBmaWxlLlRlbXBvcmFyeURpcmVjdG9yeShwcmVmaXg9J2h5Mi1yNS10
ZXN0LScpIGFzIHRkOgogICAgICAgIHdpdGggc29ja2V0LnNvY2tldCgpIGFzIHM6cy5iaW5kKCgn
MTI3LjAuMC4xJywwKSk7IHBvcnQ9cy5nZXRzb2NrbmFtZSgpWzFdCiAgICAgICAgY29uZj1QYXRo
KHRkKS8nY2xpZW50LnlhbWwnOyBjb25mLndyaXRlX3RleHQoZHVtcF95YW1sKHsnc2VydmVyJzon
MTI3LjAuMC4xOjQ0MycsJ2F1dGgnOm9ialsnYXV0aCddWydwYXNzd29yZCddLCd0bHMnOnsnc25p
JzpuYW1lLCdpbnNlY3VyZSc6RmFsc2UsJ2NhJzpzdHIoY2VydCl9LCdzb2NrczUnOnsnbGlzdGVu
JzpmJzEyNy4wLjAuMTp7cG9ydH0nfX0pKTsgY29uZi5jaG1vZCgwbzYwMCkKICAgICAgICB3aXRo
IChQYXRoKHRkKS8nY2xpZW50LmxvZycpLm9wZW4oJ3diJykgYXMgbG9nOgogICAgICAgICAgICBw
PXN1YnByb2Nlc3MuUG9wZW4oW3N0cihCSU4pLCdjbGllbnQnLCctYycsc3RyKGNvbmYpXSxzdGRv
dXQ9bG9nLHN0ZGVycj1sb2cpCiAgICAgICAgICAgIHRyeToKICAgICAgICAgICAgICAgIGZvciBf
IGluIHJhbmdlKDYwKToKICAgICAgICAgICAgICAgICAgICBpZiBwLnBvbGwoKSBpcyBub3QgTm9u
ZTogZmFpbCgnTG9jYWwgYXV0aGVudGljYXRlZCBUTFMgY2xpZW50IGV4aXRlZCcpCiAgICAgICAg
ICAgICAgICAgICAgdHJ5OgogICAgICAgICAgICAgICAgICAgICAgICB3aXRoIHNvY2tldC5jcmVh
dGVfY29ubmVjdGlvbigoJzEyNy4wLjAuMScscG9ydCksdGltZW91dD0uMik6IGJyZWFrCiAgICAg
ICAgICAgICAgICAgICAgZXhjZXB0IE9TRXJyb3I6IHRpbWUuc2xlZXAoLjI1KQogICAgICAgICAg
ICAgICAgZWxzZTogZmFpbCgnTG9jYWwgU09DS1MgbGlzdGVuZXIgdW5hdmFpbGFibGUnKQogICAg
ICAgICAgICAgICAgZm9yIHVybCBpbiAoJ2h0dHBzOi8vd3d3Lmdvb2dsZS5jb20vZ2VuZXJhdGVf
MjA0JywnaHR0cHM6Ly93d3cuY2xvdWRmbGFyZS5jb20vJyk6CiAgICAgICAgICAgICAgICAgICAg
cj1jbWQoJ2N1cmwnLCctLW5vcHJveHknLCcnLCctLXByb3h5JyxmJ3NvY2tzNWg6Ly8xMjcuMC4w
LjE6e3BvcnR9JywnLS1jb25uZWN0LXRpbWVvdXQnLCc4JywnLS1tYXgtdGltZScsJzE1JywnLXNT
JywnLW8nLCcvZGV2L251bGwnLCctdycsJyV7aHR0cF9jb2RlfScsdXJsLHRpbWVvdXQ9MTgsY2hl
Y2s9RmFsc2UpCiAgICAgICAgICAgICAgICAgICAgaWYgcC5wb2xsKCkgaXMgTm9uZSBhbmQgci5y
ZXR1cm5jb2RlPT0wIGFuZCByLnN0ZG91dC5zdHJpcCgpLmlzZGlnaXQoKSBhbmQgMjAwPD1pbnQo
ci5zdGRvdXQuc3RyaXAoKSk8NDAwOiByZWNvcmQoJ1BBU1MnLCdMb2NhbCB2ZXJpZmllZCBUTFMg
KyBhdXRoZW50aWNhdGVkIEhZMiBIVFRQUycpOyByZXR1cm4KICAgICAgICAgICAgICAgIGZhaWwo
J0xvY2FsIEhZMiBIVFRQUyB0ZXN0IGZhaWxlZCAobm8gZXh0ZXJuYWwgY2xpZW50IGNsYWltKScp
CiAgICAgICAgICAgIGZpbmFsbHk6CiAgICAgICAgICAgICAgICBpZiBwLnBvbGwoKSBpcyBOb25l
OgogICAgICAgICAgICAgICAgICAgIHAudGVybWluYXRlKCkKICAgICAgICAgICAgICAgICAgICB0
cnk6cC53YWl0KHRpbWVvdXQ9NCkKICAgICAgICAgICAgICAgICAgICBleGNlcHQgc3VicHJvY2Vz
cy5UaW1lb3V0RXhwaXJlZDpwLmtpbGwoKTtwLndhaXQoKQoKZGVmIGJ1bmRsZShvYmosbmFtZSxj
ZXJ0LGlkZW50LGxhYmVsKToKICAgIHN0YWdlKCdjbGllbnRfYnVuZGxlJykKICAgICMgQSBVUkkg
Y2Fubm90IGNhcnJ5IHRoZSBjb21wbGV0ZSBQRU0gZm9yIGV2ZXJ5IGNsaWVudC4gVmVyaWZpY2F0
aW9uIHN0YXlzIGVuYWJsZWQ6IGluc2VjdXJlPTAuCiAgICBhdXRoPW9ialsnYXV0aCddWydwYXNz
d29yZCddOyBxdWVyeT11cmxsaWIucGFyc2UudXJsZW5jb2RlKHsnc25pJzpuYW1lLCdpbnNlY3Vy
ZSc6JzAnfSkKICAgIHVyaT1mJ2h5c3RlcmlhMjovL3t1cmxsaWIucGFyc2UucXVvdGUoYXV0aCxz
YWZlPSIiKX1Ae2lkZW50WyJwdWJsaWNfaXAiXX06NDQzLz97cXVlcnl9I3t1cmxsaWIucGFyc2Uu
cXVvdGUobGFiZWwsc2FmZT0iIil9XG4nCiAgICB0YXJnZXQ9UGF0aCgnL3Jvb3QvaHkyLXI1LWNs
aWVudC1idW5kbGUudGFyLmd6Jyk7IHRleHRmaWxlPVBhdGgoJy9yb290L2h5Mi1yNS1jbGllbnQu
dHh0JykKICAgIHdpdGggdGVtcGZpbGUuVGVtcG9yYXJ5RGlyZWN0b3J5KHByZWZpeD0naHkyLXI1
LWJ1bmRsZS0nKSBhcyB0ZDoKICAgICAgICBkPVBhdGgodGQpOyAoZC8nbm9kZS11cmkudHh0Jyku
d3JpdGVfdGV4dCh1cmkpOyBzaHV0aWwuY29weWZpbGUoY2VydCxkLydzZXJ2ZXIuY3J0JykKICAg
ICAgICAoZC8nY2xpZW50LnlhbWwnKS53cml0ZV90ZXh0KGR1bXBfeWFtbCh7J3NlcnZlcic6aWRl
bnRbJ3B1YmxpY19pcCddKyc6NDQzJywnYXV0aCc6YXV0aCwndGxzJzp7J3NuaSc6bmFtZSwnaW5z
ZWN1cmUnOkZhbHNlLCdjYSc6J3NlcnZlci5jcnQnfSwnc29ja3M1Jzp7J2xpc3Rlbic6JzEyNy4w
LjAuMToxMDgwJ319KSkKICAgICAgICAoZC8nUkVBRE1FLnR4dCcpLndyaXRlX3RleHQoJ1ByaXZh
dGUgYnVuZGxlOiBVUkkgYW5kIFlBTUwgY29udGFpbiBwYXNzd29yZC4gRG8gbm90IHVwbG9hZCBw
dWJsaWNseS4gdjJyYXlOOiBzaW5nLWJveCwgaW1wb3J0IFVSSSwgcGFzdGUgZnVsbCBzZXJ2ZXIu
Y3J0IFBFTSBpbnRvIGZpeGVkIGNlcnRpZmljYXRlLCBzZXQgU05JIHRvICcrbmFtZSsnLCBBbGxv
d0luc2VjdXJlIE9GRjsgdGVzdCBhY3R1YWwgYnJvd3NpbmcuIFVSSSBhbG9uZSBkb2VzIG5vdCBj
YXJyeSBQRU0uIEV4aXN0aW5nIGNlcnRpZmljYXRlIGlzIHJldGFpbmVkIGluIHJlcGFpciBtb2Rl
LlxuJykKICAgICAgICBmb3IgZmlsZSBpbiBkLml0ZXJkaXIoKTogZmlsZS5jaG1vZCgwbzYwMCkK
ICAgICAgICB3aXRoIHRhcmZpbGUub3BlbihkLydidW5kbGUudGFyLmd6JywndzpneicpIGFzIHQ6
CiAgICAgICAgICAgIGZvciBmbiBpbiAoJ25vZGUtdXJpLnR4dCcsJ3NlcnZlci5jcnQnLCdjbGll
bnQueWFtbCcsJ1JFQURNRS50eHQnKTogdC5hZGQoZC9mbixhcmNuYW1lPWZuKQogICAgICAgIGF0
b21pYyh0YXJnZXQsKGQvJ2J1bmRsZS50YXIuZ3onKS5yZWFkX2J5dGVzKCkpOyBhdG9taWModGV4
dGZpbGUsdXJpKQogICAgcmVjb3JkKCdQQVNTJywnUHJpdmF0ZSBjbGllbnQgYnVuZGxlIC9yb290
L2h5Mi1yNS1jbGllbnQtYnVuZGxlLnRhci5neiAobm8ga2V5L3Rva2VuKScpCgpkZWYgc2VjdXJl
X2ZpbGVzKGdpZCk6CiAgICAjIE5ldmVyIHRvdWNoIE9DSSBuZXR3b3JrLCBTU0gsIG9yIG90aGVy
IHNlcnZpY2UgZmlsZXMuCiAgICBpZiBDRkcucGFyZW50LmlzX3N5bWxpbmsoKSBvciBDRkcucGFy
ZW50LnN0YXQoKS5zdF91aWQhPTA6IGZhaWwoJ1Vuc2FmZSBIWTIgZGlyZWN0b3J5JykKICAgIG9z
LmNob3duKENGRy5wYXJlbnQsMCxnaWQpOyBvcy5jaG1vZChDRkcucGFyZW50LDBvNzUwKQogICAg
Zm9yIHAgaW4gKENGRyxQYXRoKCcvZXRjL2h5c3RlcmlhL3NlcnZlci5jcnQnKSxQYXRoKCcvZXRj
L2h5c3RlcmlhL3NlcnZlci5rZXknKSk6CiAgICAgICAgaWYgbm90IHJlZ3VsYXIocCkgb3IgcC5z
dGF0KCkuc3RfdWlkIT0wOiBmYWlsKGYnVW5zYWZlIGZpbGUgb3duZXIvdHlwZToge3B9JykKICAg
ICAgICBvcy5jaG93bihwLDAsZ2lkKTsgb3MuY2htb2QocCwwbzY0MCkKICAgIGZvciBwIGluIChD
RkcsUGF0aCgnL2V0Yy9oeXN0ZXJpYS9zZXJ2ZXIuY3J0JyksUGF0aCgnL2V0Yy9oeXN0ZXJpYS9z
ZXJ2ZXIua2V5JykpOgogICAgICAgIGNtZCgncnVudXNlcicsJy11JywnaHlzdGVyaWEnLCctLScs
J3Rlc3QnLCctcicscCkKICAgIGZvciBwIGluIENGRy5wYXJlbnQuZ2xvYignY29uZmlnLnlhbWwu
cHJlLXVuaWZpZWQuKicpOgogICAgICAgIGlmIHJlZ3VsYXIocCkgYW5kIHAuc3RhdCgpLnN0X3Vp
ZD09MDogb3MuY2htb2QocCwwbzYwMCkKCmRlZiBwcmVwYXJlX2V4aXN0aW5nKGlkZW50LGxhYmVs
KToKICAgIHN0YWdlKCdleGlzdGluZ19oeTInKQogICAgaWYgQ0ZHLnBhcmVudC5pc19zeW1saW5r
KCkgb3Igbm90IHJlZ3VsYXIoQ0ZHKSBvciBDRkcuc3RhdCgpLnN0X3VpZCE9MCBvciBub3QgbGlz
dGVuZXJfb2soKSBvciBub3QgZW5hYmxlZChTRVJWSUNFKTogZmFpbCgnRXhpc3Rpbmcgc2Vydmlj
ZS9VRFA0NDMgdW5oZWFsdGh5IG9yIG5vdCBlbmFibGVkOyBubyBibGluZCByZXBhaXInKQogICAg
Z2lkPXNlcnZpY2VfZ3JvdXAoKTsgb2xkPUNGRy5yZWFkX2J5dGVzKCk7IG9iaj1sb2FkX3lhbWwo
Q0ZHKTsgbmV3b2JqPXJlcGFpcl9jb25maWcob2JqKQogICAgY2VydD1QYXRoKG9ialsndGxzJ11b
J2NlcnQnXSk7IGtleT1QYXRoKG9ialsndGxzJ11bJ2tleSddKTsgbmFtZT10bHNfaWRlbnRpdHko
Y2VydCxrZXksaWRlbnRbJ3B1YmxpY19pcCddKQogICAgbG9jYWxfdGVzdChvYmosbmFtZSxjZXJ0
KSAjIHByb3ZlIG9yaWdpbmFsIGxvY2FsIHNlcnZpY2UgYmVmb3JlIHJlc3RhcnQKICAgIGF0b21p
YyhMT0cvJ2NvbmZpZy5iZWZvcmUueWFtbCcsb2xkKQogICAgc2VjdXJlX2ZpbGVzKGdpZCkKICAg
IGlmIG5ld29iaiE9b2JqOgogICAgICAgICMgQ29uZmlnIGZpbGUgcmVhZGFibGUgYnkgbm9uLXJv
b3Qgc2VydmljZSB1c2VyOyBZQU1MIHN1ZmZpeCByZXF1aXJlZC4KICAgICAgICBmZCx0PXRlbXBm
aWxlLm1rc3RlbXAocHJlZml4PScucjUtJyxzdWZmaXg9Jy55YW1sJyxkaXI9Q0ZHLnBhcmVudCk7
IG9zLmNsb3NlKGZkKTsgdGVtcD1QYXRoKHQpCiAgICAgICAgY2hhbmdlZD1GYWxzZQogICAgICAg
IHRyeToKICAgICAgICAgICAgYXRvbWljKHRlbXAsZHVtcF95YW1sKG5ld29iaiksMG82NDAsZ2lk
KTsgYWNsX3Rlc3QodGVtcCxpZGVudCkKICAgICAgICAgICAgaWYgQ0ZHLnJlYWRfYnl0ZXMoKSE9
b2xkOiBmYWlsKCdDb25maWcgY2hhbmdlZCBjb25jdXJyZW50bHknKQogICAgICAgICAgICBvcy5y
ZXBsYWNlKHRlbXAsQ0ZHKTsgY2hhbmdlZD1UcnVlCiAgICAgICAgICAgIHN0YWdlKCdyZXBhaXJf
cmVzdGFydCcpOyBjbWQoJ3N5c3RlbWN0bCcsJ3Jlc3RhcnQnLFNFUlZJQ0UsdGltZW91dD02MCkK
ICAgICAgICAgICAgaWYgbm90IGxpc3RlbmVyX29rKCk6IGZhaWwoJ0hZMiBsaXN0ZW5lciBhZnRl
ciByZXBhaXIgbWlzc2luZycpCiAgICAgICAgICAgIGxvY2FsX3Rlc3QobmV3b2JqLG5hbWUsY2Vy
dCkKICAgICAgICBleGNlcHQgQmFzZUV4Y2VwdGlvbjoKICAgICAgICAgICAgaWYgY2hhbmdlZDoK
ICAgICAgICAgICAgICAgIHRyeToKICAgICAgICAgICAgICAgICAgICBhdG9taWMoQ0ZHLG9sZCww
bzY0MCxnaWQpOyBjbWQoJ3N5c3RlbWN0bCcsJ3Jlc3RhcnQnLFNFUlZJQ0UsdGltZW91dD02MCkK
ICAgICAgICAgICAgICAgICAgICBpZiBub3QgbGlzdGVuZXJfb2soKTpmYWlsKCdPcmlnaW5hbCBs
aXN0ZW5lciBub3QgcmVzdG9yZWQnKQogICAgICAgICAgICAgICAgICAgIHJlY29yZCgnUk9MTEJB
Q0tfUEFTUycsJ09yaWdpbmFsIGNvbmZpZyByZXN0b3JlZDsgY2VydGlmaWNhdGUvcGFzc3dvcmQg
dW5jaGFuZ2VkJykKICAgICAgICAgICAgICAgIGV4Y2VwdCBFeGNlcHRpb24gYXMgZTpyZWNvcmQo
J1JPTExCQUNLX0ZBSUxFRCcsc3RyKGUpKQogICAgICAgICAgICByYWlzZQogICAgICAgIGZpbmFs
bHk6CiAgICAgICAgICAgIGlmIHRlbXAuZXhpc3RzKCk6IHRlbXAudW5saW5rKCkKICAgIGVsc2U6
IGFjbF90ZXN0KENGRyxpZGVudCk7IHJlY29yZCgnTk9fQ0hBTkdFJywnU2VjdXJpdHkgY29uZmln
IGFscmVhZHkgbWF0Y2hlczsgbm8gcmVzdGFydCcpCiAgICBidW5kbGUobmV3b2JqLG5hbWUsY2Vy
dCxpZGVudCxsYWJlbCkKICAgIHJldHVybiBuZXdvYmoKCmRlZiBmcmVzaChpZGVudCxsYWJlbCk6
CiAgICBzdGFnZSgnZnJlc2hfcHJlZmxpZ2h0JykKICAgIGlmIGFueShwLmV4aXN0cygpIG9yIHAu
aXNfc3ltbGluaygpIGZvciBwIGluIChCSU4sQ0ZHLFBhdGgoJy9ldGMvaHlzdGVyaWEvc2VydmVy
LmNydCcpLFBhdGgoJy9ldGMvaHlzdGVyaWEvc2VydmVyLmtleScpKSkgb3IgY21kKCdzeXN0ZW1j
dGwnLCdjYXQnLFNFUlZJQ0UsY2hlY2s9RmFsc2UpLnJldHVybmNvZGU9PTA6IGZhaWwoJ0V4aXN0
aW5nIEhZMiBmaWxlcy9zZXJ2aWNlOyBjaG9vc2UgcmVwYWlyIGFmdGVyIHJldmlldycpCiAgICBp
ZiBvdXQoJ3NzJywnLUgnLCctbHVuJywnc3BvcnQgPSA6NDQzJyk6IGZhaWwoJ1VEUDQ0MyBvY2N1
cGllZCcpCiAgICBmdz1maXJld2FsbF9wcmVwYXJlKCk7IGluc3RhbGxlZD1GYWxzZTsgc3RhcnRl
ZD1GYWxzZQogICAgdHJ5OgogICAgICAgIGZpcmV3YWxsX2FwcGx5KGZ3KQogICAgICAgIHN0YWdl
KCdvZmZpY2lhbF9pbnN0YWxsJykKICAgICAgICB3aXRoIHRlbXBmaWxlLlRlbXBvcmFyeURpcmVj
dG9yeShwcmVmaXg9J2h5Mi1yNS1vZmZpY2lhbC0nKSBhcyB0ZDoKICAgICAgICAgICAgc2NyaXB0
PVBhdGgodGQpLydpbnN0YWxsLnNoJwogICAgICAgICAgICBjbWQoJ2N1cmwnLCctZnNTTCcsJy0t
Y29ubmVjdC10aW1lb3V0JywnMTAnLCctLW1heC10aW1lJywnOTAnLCdodHRwczovL2dldC5oeTIu
c2gvJywnLW8nLHNjcmlwdCx0aW1lb3V0PTEwMCkKICAgICAgICAgICAgcmVjb3JkKCdJTlNUQUxM
RVJfU0hBMjU2JyxzaGEoc2NyaXB0KSkKICAgICAgICAgICAgY21kKCdlbnYnLCdIWVNURVJJQV9V
U0VSPWh5c3RlcmlhJywnYmFzaCcsc2NyaXB0LCctLXZlcnNpb24nLFZFUlNJT04sdGltZW91dD0z
MDApOyBpbnN0YWxsZWQ9VHJ1ZQogICAgICAgIGdpZD1zZXJ2aWNlX2dyb3VwKCk7IGNtZCgnc3lz
dGVtY3RsJywnc3RvcCcsU0VSVklDRSx0aW1lb3V0PTYwKQogICAgICAgIGlmIG5vdCByZWd1bGFy
KENGRyk6ZmFpbCgnTWlzc2luZyBvZmZpY2lhbCBzYW1wbGUgY29uZmlnJykKICAgICAgICBhdG9t
aWMoTE9HLydvZmZpY2lhbC1zYW1wbGUueWFtbCcsQ0ZHLnJlYWRfYnl0ZXMoKSkKICAgICAgICBp
ZiBDRkcucGFyZW50LmlzX3N5bWxpbmsoKTpmYWlsKCdVbnNhZmUgSFkyIGRpcmVjdG9yeScpCiAg
ICAgICAgb3MuY2hvd24oQ0ZHLnBhcmVudCwwLGdpZCk7IG9zLmNobW9kKENGRy5wYXJlbnQsMG83
NTApCiAgICAgICAgY2VydD1QYXRoKCcvZXRjL2h5c3RlcmlhL3NlcnZlci5jcnQnKTsga2V5PVBh
dGgoJy9ldGMvaHlzdGVyaWEvc2VydmVyLmtleScpCiAgICAgICAgaWYgY2VydC5leGlzdHMoKSBv
ciBrZXkuZXhpc3RzKCkgb3IgY2VydC5pc19zeW1saW5rKCkgb3Iga2V5LmlzX3N5bWxpbmsoKTpm
YWlsKCdVbmV4cGVjdGVkIGNlcnRpZmljYXRlIGZpbGVzJykKICAgICAgICBuYW1lPSdoeTIuaW52
YWxpZCcgIyBsb2NhbCBjZXJ0aWZpY2F0ZSBpZGVudGl0eSBvbmx5OyBubyBETlMgbG9va3VwIG9y
IHB1YmxpYyBkb21haW4gcmVxdWlyZWQKICAgICAgICB3aXRoIHRlbXBmaWxlLlRlbXBvcmFyeURp
cmVjdG9yeShwcmVmaXg9J2h5Mi1yNS1jZXJ0LScpIGFzIHRkOgogICAgICAgICAgICBjLGs9UGF0
aCh0ZCkvJ2NlcnQucGVtJyxQYXRoKHRkKS8na2V5LnBlbScKICAgICAgICAgICAgY21kKCdvcGVu
c3NsJywncmVxJywnLXg1MDknLCctbmV3a2V5JywncnNhOjIwNDgnLCctc2hhMjU2JywnLWRheXMn
LCczNjUwJywnLW5vZGVzJywnLWtleW91dCcsaywnLW91dCcsYywnLXN1YmonLCcvQ049JytuYW1l
LCctYWRkZXh0Jywnc3ViamVjdEFsdE5hbWU9RE5TOicrbmFtZSsnLElQOicraWRlbnRbJ3B1Ymxp
Y19pcCddLHRpbWVvdXQ9NjApCiAgICAgICAgICAgIGF0b21pYyhjZXJ0LGMucmVhZF9ieXRlcygp
LDBvNjQwLGdpZCk7IGF0b21pYyhrZXksay5yZWFkX2J5dGVzKCksMG82NDAsZ2lkKQogICAgICAg
IGltcG9ydCBzZWNyZXRzCiAgICAgICAgb2JqPXsnbGlzdGVuJzonMC4wLjAuMDo0NDMnLCd0bHMn
OnsnY2VydCc6c3RyKGNlcnQpLCdrZXknOnN0cihrZXkpfSwnYXV0aCc6eyd0eXBlJzoncGFzc3dv
cmQnLCdwYXNzd29yZCc6c2VjcmV0cy50b2tlbl9oZXgoMzIpfSwnY29uZ2VzdGlvbic6eyd0eXBl
JzonYmJyJywnYmJyUHJvZmlsZSc6J3N0YW5kYXJkJ30sJ21hc3F1ZXJhZGUnOlNUQVRJQywnYWNs
Jzp7J2lubGluZSc6QUNMfX0KICAgICAgICBhdG9taWMoQ0ZHLGR1bXBfeWFtbChvYmopLDBvNjQw
LGdpZCk7IHNlY3VyZV9maWxlcyhnaWQpCiAgICAgICAgaWYgdGxzX2lkZW50aXR5KGNlcnQsa2V5
LGlkZW50WydwdWJsaWNfaXAnXSkhPW5hbWU6ZmFpbCgnVW5leHBlY3RlZCBuZXcgY2VydGlmaWNh
dGUgaWRlbnRpdHknKQogICAgICAgIGFjbF90ZXN0KENGRyxpZGVudCk7IHN0YWdlKCdmcmVzaF9z
dGFydCcpOyBjbWQoJ3N5c3RlbWN0bCcsJ2VuYWJsZScsJy0tbm93JyxTRVJWSUNFLHRpbWVvdXQ9
NjApOyBzdGFydGVkPVRydWUKICAgICAgICBpZiBub3QgbGlzdGVuZXJfb2soKSBvciBub3QgZW5h
YmxlZChTRVJWSUNFKTogZmFpbCgnRnJlc2ggc2VydmljZS9VRFA0NDMgbm90IHJlYWR5JykKICAg
ICAgICBsb2NhbF90ZXN0KG9iaixuYW1lLGNlcnQpOyBidW5kbGUob2JqLG5hbWUsY2VydCxpZGVu
dCxsYWJlbCkKICAgICAgICByZXR1cm4gb2JqCiAgICBleGNlcHQgQmFzZUV4Y2VwdGlvbjoKICAg
ICAgICAjIExlYXZlIG9mZmljaWFsIGJpbmFyaWVzIGFuZCBjcmVkZW50aWFscyBmb3IgZGlhZ25v
c2lzOyBkbyBub3QgZGVsZXRlIHBhY2thZ2Uvc3lzdGVtIGFzc2V0cy4KICAgICAgICBpZiBpbnN0
YWxsZWQgb3IgY21kKCdzeXN0ZW1jdGwnLCdjYXQnLFNFUlZJQ0UsY2hlY2s9RmFsc2UpLnJldHVy
bmNvZGU9PTA6CiAgICAgICAgICAgIHA9Y21kKCdzeXN0ZW1jdGwnLCdkaXNhYmxlJywnLS1ub3cn
LFNFUlZJQ0UsdGltZW91dD02MCxjaGVjaz1GYWxzZSkKICAgICAgICAgICAgaWYgcC5yZXR1cm5j
b2RlIG9yIGFjdGl2ZShTRVJWSUNFKTogcmVjb3JkKCdST0xMQkFDS19GQUlMRUQnLCdDYW5ub3Qg
Y29uZmlybSBmcmVzaCBzZXJ2aWNlIHN0b3BwZWQ7IHJldGFpbiBmaXJld2FsbCBhbmQgZmlsZXMn
KTsgcmFpc2UKICAgICAgICAgICAgcmVjb3JkKCdST0xMQkFDS19QQVNTJywnRnJlc2ggc2Vydmlj
ZSBzdG9wcGVkOyBmaWxlcyByZXRhaW5lZCBmb3IgZGlhZ25vc2lzLCBubyBibGluZCByZXRyeScp
CiAgICAgICAgZmlyZXdhbGxfcm9sbGJhY2soZncpOyByYWlzZQoKTU9OSVRPUl9URU1QTEFURSA9
ICcjIS91c3IvYmluL2VudiBweXRob24zXG5pbXBvcnQgY2FsZW5kYXJcbmltcG9ydCBmY250bFxu
aW1wb3J0IGpzb25cbmltcG9ydCBsb2dnaW5nXG5pbXBvcnQgb3NcbmltcG9ydCBzaHV0aWxcbmlt
cG9ydCBzb2NrZXRcbmltcG9ydCBzdGF0XG5pbXBvcnQgc3VicHJvY2Vzc1xuaW1wb3J0IHN5c1xu
aW1wb3J0IHRlbXBmaWxlXG5mcm9tIGRhdGV0aW1lIGltcG9ydCBkYXRlLCBkYXRldGltZSwgdGlt
ZSwgdGltZXpvbmVcbmZyb20gbG9nZ2luZy5oYW5kbGVycyBpbXBvcnQgUm90YXRpbmdGaWxlSGFu
ZGxlclxuZnJvbSBwYXRobGliIGltcG9ydCBQYXRoXG5mcm9tIHVybGxpYi5lcnJvciBpbXBvcnQg
SFRUUEVycm9yLCBVUkxFcnJvclxuZnJvbSB1cmxsaWIucmVxdWVzdCBpbXBvcnQgUmVxdWVzdCwg
dXJsb3BlblxuXG5BQ0NPVU5UX0lEID0gX19BQ0NPVU5UX0lEX19cblNFTkRFUiA9IF9fU0VOREVS
X19cblJFQ0lQSUVOVCA9IF9fUkVDSVBJRU5UX19cbklOVEVSRkFDRSA9IF9fSU5URVJGQUNFX19c
bk5PREVfTEFCRUwgPSBfX0xBQkVMX19cblFVT1RBX0dCID0gX19RVU9UQV9fXG5UT0tFTl9GSUxF
ID0gUGF0aCgiL2V0Yy9oeTItdHJhZmZpYy1tb25pdG9yL2Nsb3VkZmxhcmVfYXBpX3Rva2VuIilc
blNUQVRFX0RJUiA9IFBhdGgoIi92YXIvbGliL2h5Mi10cmFmZmljLW1vbml0b3IiKVxuU1RBVEVf
RklMRSA9IFNUQVRFX0RJUiAvICJzdGF0ZS5qc29uIlxuTE9HX0ZJTEUgPSBQYXRoKCIvdmFyL2xv
Zy9oeTItdHJhZmZpYy1tb25pdG9yLmxvZyIpXG5MT0NLX0ZJTEUgPSBQYXRoKCIvcnVuL2xvY2sv
aHkyLXRyYWZmaWMtbW9uaXRvci5sb2NrIilcbkFQSV9VUkwgPSBmImh0dHBzOi8vYXBpLmNsb3Vk
ZmxhcmUuY29tL2NsaWVudC92NC9hY2NvdW50cy97QUNDT1VOVF9JRH0vZW1haWwvc2VuZGluZy9z
ZW5kIlxuVEhSRVNIT0xEU19HQiA9IF9fVEhSRVNIT0xEU19fXG5cbmxvZ2dlciA9IGxvZ2dpbmcu
Z2V0TG9nZ2VyKCJoeTItdHJhZmZpYy1tb25pdG9yIilcblxuXG5kZWYgc2V0dXBfbG9nZ2luZygp
OlxuICAgIGxvZ2dlci5zZXRMZXZlbChsb2dnaW5nLklORk8pXG4gICAgZm10ID0gbG9nZ2luZy5G
b3JtYXR0ZXIoIiUoYXNjdGltZSlzIFVUQyAlKGxldmVsbmFtZSlzICUobWVzc2FnZSlzIilcbiAg
ICBpbXBvcnQgdGltZSBhcyBjbG9ja1xuICAgIGZtdC5jb252ZXJ0ZXIgPSBjbG9jay5nbXRpbWVc
biAgICBmaCA9IFJvdGF0aW5nRmlsZUhhbmRsZXIoTE9HX0ZJTEUsIG1heEJ5dGVzPTEwNDg1NzYs
IGJhY2t1cENvdW50PTQsIGVuY29kaW5nPSJ1dGYtOCIpXG4gICAgZmguc2V0Rm9ybWF0dGVyKGZt
dClcbiAgICBzaCA9IGxvZ2dpbmcuU3RyZWFtSGFuZGxlcihzeXMuc3Rkb3V0KVxuICAgIHNoLnNl
dEZvcm1hdHRlcihmbXQpXG4gICAgbG9nZ2VyLmFkZEhhbmRsZXIoZmgpXG4gICAgbG9nZ2VyLmFk
ZEhhbmRsZXIoc2gpXG5cblxuZGVmIGF0b21pY19zYXZlKHN0YXRlKTpcbiAgICBTVEFURV9ESVIu
bWtkaXIocGFyZW50cz1UcnVlLCBleGlzdF9vaz1UcnVlKVxuICAgIGZkLCB0bXAgPSB0ZW1wZmls
ZS5ta3N0ZW1wKHByZWZpeD0iLnN0YXRlLSIsIGRpcj1TVEFURV9ESVIpXG4gICAgdHJ5OlxuICAg
ICAgICB3aXRoIG9zLmZkb3BlbihmZCwgInciLCBlbmNvZGluZz0idXRmLTgiKSBhcyBmOlxuICAg
ICAgICAgICAganNvbi5kdW1wKHN0YXRlLCBmLCBlbnN1cmVfYXNjaWk9RmFsc2UsIGluZGVudD0y
KVxuICAgICAgICAgICAgZi53cml0ZSgiXFxuIilcbiAgICAgICAgICAgIGYuZmx1c2goKVxuICAg
ICAgICAgICAgb3MuZnN5bmMoZi5maWxlbm8oKSlcbiAgICAgICAgb3MuY2htb2QodG1wLCAwbzYw
MClcbiAgICAgICAgb3MucmVwbGFjZSh0bXAsIFNUQVRFX0ZJTEUpXG4gICAgZXhjZXB0IEV4Y2Vw
dGlvbjpcbiAgICAgICAgdHJ5OlxuICAgICAgICAgICAgb3MudW5saW5rKHRtcClcbiAgICAgICAg
ZXhjZXB0IEZpbGVOb3RGb3VuZEVycm9yOlxuICAgICAgICAgICAgcGFzc1xuICAgICAgICByYWlz
ZVxuXG5cbmRlZiBsb2FkX3N0YXRlKCk6XG4gICAgaWYgU1RBVEVfRklMRS5pc19zeW1saW5rKCk6
XG4gICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigi54q25oCB5paH5Lu25LiN5b6X5Li656ym5Y+3
6ZO+5o6lIilcbiAgICBpZiBTVEFURV9GSUxFLmV4aXN0cygpOlxuICAgICAgICBzdCA9IFNUQVRF
X0ZJTEUuc3RhdCgpXG4gICAgICAgIGlmIHN0LnN0X3VpZCAhPSAwIG9yIHN0YXQuU19JTU9ERShz
dC5zdF9tb2RlKSAmIDBvMDc3OlxuICAgICAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKCLnirbm
gIHmlofku7bmnYPpmZDlvILluLjvvIzmi5Lnu53or7vlj5Yv6KaG55uWIilcbiAgICAgICAgd2l0
aCBTVEFURV9GSUxFLm9wZW4oZW5jb2Rpbmc9InV0Zi04IikgYXMgZjpcbiAgICAgICAgICAgIHN0
YXRlID0ganNvbi5sb2FkKGYpXG4gICAgICAgIGlmIHN0YXRlLmdldCgic2NoZW1hIikgIT0gMTpc
biAgICAgICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigi54q25oCB5paH5Lu254mI5pys5LiN5YW8
5a6577yM5ouS57ud6KaG55uWIilcbiAgICAgICAgc3RhdGUuc2V0ZGVmYXVsdCgidGhyZXNob2xk
c19zZW50Iiwge30pXG4gICAgICAgIHN0YXRlLnNldGRlZmF1bHQoInBlcmlvZHNfc2VudCIsIFtd
KVxuICAgICAgICBzdGF0ZS5zZXRkZWZhdWx0KCJtb250aGx5X3NlbnQiLCBbXSlcbiAgICAgICAg
cmV0dXJuIHN0YXRlXG5cbiAgICBzdGF0ZSA9IHtcbiAgICAgICAgInNjaGVtYSI6IDEsXG4gICAg
ICAgICJpbnN0YWxsZWRfYXQiOiBkYXRldGltZS5ub3codGltZXpvbmUudXRjKS5kYXRlKCkuaXNv
Zm9ybWF0KCksXG4gICAgICAgICJ0aHJlc2hvbGRzX3NlbnQiOiB7fSxcbiAgICAgICAgInBlcmlv
ZHNfc2VudCI6IFtdLFxuICAgICAgICAibW9udGhseV9zZW50IjogW11cbiAgICB9XG4gICAgYXRv
bWljX3NhdmUoc3RhdGUpXG4gICAgbG9nZ2VyLmluZm8oIuWIneWni+WMlueKtuaAgeaWh+S7tu+8
m+WfuuWHhuaXpeacnz0lcyIsIHN0YXRlWyJpbnN0YWxsZWRfYXQiXSlcbiAgICByZXR1cm4gc3Rh
dGVcblxuXG5kZWYgcGFyc2VfZGF0ZShvYmosIGluY2x1ZGVfZGF5PVRydWUpOlxuICAgIGlmIG5v
dCBpc2luc3RhbmNlKG9iaiwgZGljdCk6XG4gICAgICAgIHJldHVybiBOb25lXG4gICAgdHJ5Olxu
ICAgICAgICBkYXkgPSBvYmouZ2V0KCJkYXkiLCAxKSBpZiBpbmNsdWRlX2RheSBlbHNlIDFcbiAg
ICAgICAgcmV0dXJuIGRhdGUoaW50KG9ialsieWVhciJdKSwgaW50KG9ialsibW9udGgiXSksIGlu
dChkYXkpKVxuICAgIGV4Y2VwdCAoS2V5RXJyb3IsIFR5cGVFcnJvciwgVmFsdWVFcnJvcik6XG4g
ICAgICAgIHJldHVybiBOb25lXG5cblxuZGVmIHZuc3RhdF9qc29uKG1vZGUsIGxpbWl0KTpcbiAg
ICBiaW5hcnkgPSBzaHV0aWwud2hpY2goInZuc3RhdCIpXG4gICAgaWYgbm90IGJpbmFyeTpcbiAg
ICAgICAgcmFpc2UgUnVudGltZUVycm9yKCLmib7kuI3liLDnjrDmnIkgdm5TdGF077yb5LiN5Lya
6Ieq5Yqo5a6J6KOFIilcbiAgICBjcCA9IHN1YnByb2Nlc3MucnVuKFxuICAgICAgICBbYmluYXJ5
LCAiLS1qc29uIiwgbW9kZSwgc3RyKGxpbWl0KSwgIi1pIiwgSU5URVJGQUNFXSxcbiAgICAgICAg
Y2hlY2s9VHJ1ZSwgY2FwdHVyZV9vdXRwdXQ9VHJ1ZSwgdGV4dD1UcnVlLCB0aW1lb3V0PTMwXG4g
ICAgKVxuICAgIGRvYyA9IGpzb24ubG9hZHMoY3Auc3Rkb3V0KVxuICAgIGlmYWNlID0gbmV4dChc
biAgICAgICAgKHggZm9yIHggaW4gZG9jLmdldCgiaW50ZXJmYWNlcyIsIFtdKSBpZiB4LmdldCgi
bmFtZSIpID09IElOVEVSRkFDRSksXG4gICAgICAgIE5vbmVcbiAgICApXG4gICAgaWYgaWZhY2Ug
aXMgTm9uZTpcbiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKGYidm5TdGF0IOS4reaJvuS4jeWI
sOe9keWNoSB7SU5URVJGQUNFfSIpXG4gICAgaWYgc3RyKGRvYy5nZXQoImpzb252ZXJzaW9uIikp
ICE9ICIyIjpcbiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKCLkuI3mlK/mjIHnmoQgdm5TdGF0
IEpTT04g54mI5pys77yM5ouS57ud6K+v6K+75Y2V5L2NIilcbiAgICB1cGRhdGVkID0gKGlmYWNl
LmdldCgidXBkYXRlZCIpIG9yIHt9KS5nZXQoInRpbWVzdGFtcCIpXG4gICAgaWYgdXBkYXRlZCBp
cyBOb25lIG9yIG5vdCAtMTIwIDw9IGRhdGV0aW1lLm5vdyh0aW1lem9uZS51dGMpLnRpbWVzdGFt
cCgpIC0gaW50KHVwZGF0ZWQpIDw9IDEyMDA6XG4gICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigi
dm5TdGF0IOaVsOaNruacquabtOaWsOaIluaXtumXtOW8guW4uO+8jOaLkue7neWPkemAgei/h+ac
n+aKpeWRiiIpXG4gICAgcmV0dXJuIGlmYWNlXG5cblxuZGVmIGxvYWRfZGF0YSgpOlxuICAgIG1p
ID0gdm5zdGF0X2pzb24oIm0iLCAyNSlcbiAgICBkaSA9IHZuc3RhdF9qc29uKCJkIiwgNjIpXG4g
ICAgY3JlYXRlZCA9IHBhcnNlX2RhdGUoKG1pLmdldCgiY3JlYXRlZCIpIG9yIHt9KS5nZXQoImRh
dGUiKSBvciB7fSlcbiAgICBtb250aHMgPSB7fVxuICAgIGRheXMgPSB7fVxuICAgIGZvciByb3cg
aW4gKG1pLmdldCgidHJhZmZpYyIpIG9yIHt9KS5nZXQoIm1vbnRoIiwgW10pOlxuICAgICAgICBk
ID0gcGFyc2VfZGF0ZShyb3cuZ2V0KCJkYXRlIikgb3Ige30sIEZhbHNlKVxuICAgICAgICBpZiBk
OlxuICAgICAgICAgICAgbW9udGhzW2RdID0gcm93XG4gICAgZm9yIHJvdyBpbiAoZGkuZ2V0KCJ0
cmFmZmljIikgb3Ige30pLmdldCgiZGF5IiwgW10pOlxuICAgICAgICBkID0gcGFyc2VfZGF0ZShy
b3cuZ2V0KCJkYXRlIikgb3Ige30pXG4gICAgICAgIGlmIGQ6XG4gICAgICAgICAgICBkYXlzW2Rd
ID0gcm93XG4gICAgZm9yIGNvbGxlY3Rpb24gaW4gKG1vbnRocywgZGF5cyk6XG4gICAgICAgIGZv
ciByb3cgaW4gY29sbGVjdGlvbi52YWx1ZXMoKTpcbiAgICAgICAgICAgIGlmIGFueSh0eXBlKHJv
dy5nZXQoaykpIGlzIG5vdCBpbnQgb3Igcm93W2tdIDwgMCBmb3IgayBpbiAoXCdyeFwnLFwndHhc
JykpOlxuICAgICAgICAgICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigidm5TdGF0IFJYL1RYIOiu
sOW9lee8uuWkseaIlumdnuacieaViOWtl+iKguaVsCIpXG4gICAgaWYgbm90IG1vbnRoczpcbiAg
ICAgICAgcmFpc2UgUnVudGltZUVycm9yKCJ2blN0YXQg5rKh5pyJ5Y+v6K+75Y+W55qE5pyI5bqm
5pWw5o2uIilcbiAgICByZXR1cm4gbW9udGhzLCBkYXlzLCBjcmVhdGVkXG5cblxuZGVmIHJlYWRf
dG9rZW4oKTpcbiAgICBpZiBUT0tFTl9GSUxFLmlzX3N5bWxpbmsoKTpcbiAgICAgICAgcmFpc2Ug
UnVudGltZUVycm9yKCJUb2tlbiDkuI3lvpfkuLrnrKblj7fpk77mjqUiKVxuICAgIHN0ID0gVE9L
RU5fRklMRS5zdGF0KClcbiAgICBpZiBzdC5zdF91aWQgIT0gMCBvciBzdGF0LlNfSU1PREUoc3Qu
c3RfbW9kZSkgIT0gMG82MDA6XG4gICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigiVG9rZW4g5b+F
6aG75Li6IHJvb3Qg5omA5pyJ5LiU5p2D6ZmQ5Li6IDYwMCIpXG4gICAgdG9rZW4gPSBUT0tFTl9G
SUxFLnJlYWRfdGV4dChlbmNvZGluZz0idXRmLTgiKS5zdHJpcCgpXG4gICAgaWYgbm90IHRva2Vu
OlxuICAgICAgICByYWlzZSBSdW50aW1lRXJyb3IoIlRva2VuIOaWh+S7tuS4uuepuiIpXG4gICAg
cmV0dXJuIHRva2VuXG5cblxuZGVmIHNlbmRfZW1haWwoc3ViamVjdCwgYm9keSk6XG4gICAgcGF5
bG9hZCA9IHtcbiAgICAgICAgImZyb20iOiBTRU5ERVIsXG4gICAgICAgICJ0byI6IFJFQ0lQSUVO
VCxcbiAgICAgICAgInN1YmplY3QiOiBzdWJqZWN0LFxuICAgICAgICAidGV4dCI6IGJvZHlcbiAg
ICB9XG4gICAgcmVxID0gUmVxdWVzdChcbiAgICAgICAgQVBJX1VSTCxcbiAgICAgICAgZGF0YT1q
c29uLmR1bXBzKHBheWxvYWQsIGVuc3VyZV9hc2NpaT1GYWxzZSkuZW5jb2RlKCJ1dGYtOCIpLFxu
ICAgICAgICBoZWFkZXJzPXtcbiAgICAgICAgICAgICJBdXRob3JpemF0aW9uIjogZiJCZWFyZXIg
e3JlYWRfdG9rZW4oKX0iLFxuICAgICAgICAgICAgIkNvbnRlbnQtVHlwZSI6ICJhcHBsaWNhdGlv
bi9qc29uIlxuICAgICAgICB9LFxuICAgICAgICBtZXRob2Q9IlBPU1QiXG4gICAgKVxuICAgIHRy
eTpcbiAgICAgICAgd2l0aCB1cmxvcGVuKHJlcSwgdGltZW91dD0zMCkgYXMgcmVzcG9uc2U6XG4g
ICAgICAgICAgICByYXcgPSByZXNwb25zZS5yZWFkKCkuZGVjb2RlKCJ1dGYtOCIsIGVycm9ycz0i
cmVwbGFjZSIpXG4gICAgZXhjZXB0IEhUVFBFcnJvciBhcyBleGM6XG4gICAgICAgIHJhaXNlIFJ1
bnRpbWVFcnJvcihmIkNsb3VkZmxhcmUgSFRUUCB7ZXhjLmNvZGV9IikgZnJvbSBOb25lXG4gICAg
ZXhjZXB0IFVSTEVycm9yIGFzIGV4YzpcbiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKCJDbG91
ZGZsYXJlIOe9kee7nOmUmeivr++8m+WPkemAgee7k+aenOWPr+iDveacquefpe+8jOajgOafpSBB
UEkg5pel5b+XIikgZnJvbSBOb25lXG5cbiAgICByZXN1bHQgPSBqc29uLmxvYWRzKHJhdylcbiAg
ICBpZiByZXN1bHQuZ2V0KCJzdWNjZXNzIikgaXMgbm90IFRydWU6XG4gICAgICAgIHJhaXNlIFJ1
bnRpbWVFcnJvcihcbiAgICAgICAgICAgICJDbG91ZGZsYXJlIEFQSSDlpLHotKXvvJoiICtcbiAg
ICAgICAgICAgIHN0cihbZS5nZXQoImNvZGUiKSBmb3IgZSBpbiByZXN1bHQuZ2V0KCJlcnJvcnMi
LCBbXSkgaWYgaXNpbnN0YW5jZShlLCBkaWN0KV0pXG4gICAgICAgIClcbiAgICBpbmZvID0gcmVz
dWx0LmdldCgicmVzdWx0Iikgb3Ige31cbiAgICBkZWxpdmVyZWQgPSBpbmZvLmdldCgiZGVsaXZl
cmVkIikgb3IgW11cbiAgICBxdWV1ZWQgPSBpbmZvLmdldCgicXVldWVkIikgb3IgW11cbiAgICBp
ZiBSRUNJUElFTlQgbm90IGluIGRlbGl2ZXJlZCBhbmQgUkVDSVBJRU5UIG5vdCBpbiBxdWV1ZWQ6
XG4gICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcihcbiAgICAgICAgICAgICJBUEkg5oiQ5Yqf5L2G
5pS25Lu25Lq65pyq6L+b5YWlIGRlbGl2ZXJlZC9xdWV1ZWQiXG4gICAgICAgIClcbiAgICBsb2dn
ZXIuaW5mbyhcbiAgICAgICAgIumCruS7tiBBUEkg5bey5o6l5Y+X77ybZGVsaXZlcmVkPSVzIHF1
ZXVlZD0lcyBtZXNzYWdlX2lkPSVzIixcbiAgICAgICAgUkVDSVBJRU5UIGluIGRlbGl2ZXJlZCwg
UkVDSVBJRU5UIGluIHF1ZXVlZCxcbiAgICAgICAgaW5mby5nZXQoIm1lc3NhZ2VfaWQiLCAidW5r
bm93biIpXG4gICAgKVxuICAgIHJldHVybiBpbmZvLmdldCgibWVzc2FnZV9pZCIsICJ1bmtub3du
IilcblxuXG5kZWYgcmVzb3VyY2Vfc25hcHNob3QoKTpcbiAgICB0cnk6XG4gICAgICAgIGltcG9y
dCB0aW1lIGFzIGNsb2NrXG4gICAgICAgIGRlZiBjcHVfY291bnRzKCk6XG4gICAgICAgICAgICB2
ID0gW2ludCh4KSBmb3IgeCBpbiBQYXRoKCIvcHJvYy9zdGF0IikucmVhZF90ZXh0KCkuc3BsaXRs
aW5lcygpWzBdLnNwbGl0KClbMTo5XV1cbiAgICAgICAgICAgIHJldHVybiBzdW0odiksIHZbM10g
KyB2WzRdXG4gICAgICAgIGEsIGFpID0gY3B1X2NvdW50cygpXG4gICAgICAgIGNsb2NrLnNsZWVw
KDAuNSlcbiAgICAgICAgYiwgYmkgPSBjcHVfY291bnRzKClcbiAgICAgICAgY3B1ID0gMTAwICog
KDEgLSAoYmktYWkpLyhiLWEpKSBpZiBiID4gYSBlbHNlIDBcbiAgICAgICAgbSA9IHt9XG4gICAg
ICAgIGZvciBsaW5lIGluIFBhdGgoIi9wcm9jL21lbWluZm8iKS5yZWFkX3RleHQoKS5zcGxpdGxp
bmVzKCk6XG4gICAgICAgICAgICBrZXksIHZhbCA9IGxpbmUuc3BsaXQoIjoiLCAxKVxuICAgICAg
ICAgICAgaWYga2V5IGluICgiTWVtVG90YWwiLCAiTWVtQXZhaWxhYmxlIik6XG4gICAgICAgICAg
ICAgICAgbVtrZXldID0gaW50KHZhbC5zcGxpdCgpWzBdKVxuICAgICAgICBtZW0gPSAxMDAgKiAo
MSAtIG1bIk1lbUF2YWlsYWJsZSJdL21bIk1lbVRvdGFsIl0pXG4gICAgICAgIGRpc2sgPSBzaHV0
aWwuZGlza191c2FnZSgiLyIpXG4gICAgICAgIGRpc2tfcGN0ID0gMTAwICogZGlzay51c2VkIC8g
KGRpc2sudXNlZCArIGRpc2suZnJlZSlcbiAgICAgICAgcmV0dXJuIFsi6LWE5rqQ5b+r54Wn77yI
5Y+R6YCB5pe254K577yM6Z2e5ZGo5pyf5Z2H5YC877yJ77yaIixcbiAgICAgICAgICAgICAgICBm
IkNQVSB7Y3B1Oi4xZn0l77yb5YaF5a2YIHttZW06LjFmfSXvvJvmoLnliIbljLoge2Rpc2tfcGN0
Oi4xZn0lIixcbiAgICAgICAgICAgICAgICBmIuagueWIhuWMuu+8muaAuyB7ZGlzay50b3RhbC8x
MDI0KiozOi4yZn0gR2lC77yM5bey55SoIHtkaXNrLnVzZWQvMTAyNCoqMzouMmZ9IEdpQu+8jOWP
r+eUqCB7ZGlzay5mcmVlLzEwMjQqKjM6LjJmfSBHaUIiXVxuICAgIGV4Y2VwdCBFeGNlcHRpb24g
YXMgZXhjOlxuICAgICAgICBsb2dnZXIud2FybmluZygi6LWE5rqQ5b+r54Wn6K+75Y+W5aSx6LSl
77yaJXMiLCB0eXBlKGV4YykuX19uYW1lX18pXG4gICAgICAgIHJldHVybiBbIui1hOa6kOW/q+eF
p++8muivu+WPluWksei0pe+8jOS4jeW9seWTjea1gemHj+e7n+iuoeOAgiJdXG5cblxuZGVmIHNl
bmRfcmVwb3J0KHN1YmplY3QsIGJvZHkpOlxuICAgIGRpc2NsYWltZXIgPSAiXFxuIi5qb2luKFtc
biAgICAgICAgIuiKgueCue+8miIgKyBOT0RFX0xBQkVMLFxuICAgICAgICBfX0RJU0NMQUlNRVJf
XyxcbiAgICAgICAgIummluasoee7n+iuoeaciOS7jiB2blN0YXQg5bu65bqT5byA5aeL77yM5bu6
5bqT5LmL5YmN5Y+K5b2T5aSp5pep5pyf55qE5rWB6YeP5LiN5Y+v5oGi5aSN77yb5YWz5py644CB
6YeH6ZuG5pWF6Zqc5oiW6K6h5pWw5Zmo6YeN572u5Lmf5Y+v6IO96YCg5oiQ5ryP6K6h44CCIixc
biAgICAgICAgKnJlc291cmNlX3NuYXBzaG90KCksXG4gICAgXSlcbiAgICByZXR1cm4gc2VuZF9l
bWFpbChOT0RFX0xBQkVMICsgIu+9nCIgKyBzdWJqZWN0LCBib2R5ICsgIlxcblxcbiIgKyBkaXNj
bGFpbWVyKVxuXG5cbmRlZiBmbXRfYnl0ZXModmFsdWUpOlxuICAgIHJldHVybiAoXG4gICAgICAg
IGYie3ZhbHVlIC8gMV8wMDBfMDAwXzAwMDouM2Z9IEdC77yI5Y2B6L+b5Yi277yJIC8gIlxuICAg
ICAgICBmInt2YWx1ZSAvIDFfMDAwXzAwMF8wMDBfMDAwOi42Zn0gVEIgLyAiXG4gICAgICAgIGYi
e3ZhbHVlIC8gKDEwMjQgKiogMyk6LjNmfSBHaUIiXG4gICAgKVxuXG5cbmRlZiBtb250aF9zdGFy
dChkKTpcbiAgICByZXR1cm4gZGF0ZShkLnllYXIsIGQubW9udGgsIDEpXG5cblxuZGVmIG5leHRf
bW9udGgoZCk6XG4gICAgaWYgZC5tb250aCA9PSAxMjpcbiAgICAgICAgcmV0dXJuIGRhdGUoZC55
ZWFyICsgMSwgMSwgMSlcbiAgICByZXR1cm4gZGF0ZShkLnllYXIsIGQubW9udGggKyAxLCAxKVxu
XG5cbmRlZiBtb250aF9rZXkoZCk6XG4gICAgcmV0dXJuIGYie2QueWVhcjowNGR9LXtkLm1vbnRo
OjAyZH0iXG5cblxuZGVmIGN1cnJlbnRfbW9udGhfdHgobW9udGhzLCB0b2RheSk6XG4gICAgcm93
ID0gbW9udGhzLmdldChtb250aF9zdGFydCh0b2RheSkpXG4gICAgaWYgcm93IGlzIE5vbmUgb3Ig
InR4IiBub3QgaW4gcm93OlxuICAgICAgICByYWlzZSBSdW50aW1lRXJyb3IoZiJ2blN0YXQg57y6
5bCR5b2T5YmN5pyI5Lu9IHttb250aF9rZXkodG9kYXkpfSDnmoQgVFgiKVxuICAgIHJldHVybiBp
bnQocm93WyJ0eCJdKVxuXG5cbmRlZiBjaGVja190aHJlc2hvbGRzKHN0YXRlLCBtb250aHMsIHRv
ZGF5LCBjcmVhdGVkKTpcbiAgICB0eCA9IGN1cnJlbnRfbW9udGhfdHgobW9udGhzLCB0b2RheSlc
biAgICBrZXkgPSBtb250aF9rZXkodG9kYXkpXG4gICAgc2VudCA9IHNldChpbnQoeCkgZm9yIHgg
aW4gc3RhdGVbInRocmVzaG9sZHNfc2VudCJdLmdldChrZXksIFtdKSlcbiAgICBjcm9zc2VkID0g
W1xuICAgICAgICB0aHJlc2hvbGQgZm9yIHRocmVzaG9sZCBpbiBUSFJFU0hPTERTX0dCXG4gICAg
ICAgIGlmIHR4ID49IHRocmVzaG9sZCAqIDFfMDAwXzAwMF8wMDAgYW5kIHRocmVzaG9sZCBub3Qg
aW4gc2VudFxuICAgIF1cbiAgICBpZiBub3QgY3Jvc3NlZDpcbiAgICAgICAgbG9nZ2VyLmluZm8o
IumYiOWAvOajgOafpe+8muacrOaciCBUWD0lc++8m+aXoOaWsOmYiOWAvOinpuWPkSIsIGZtdF9i
eXRlcyh0eCkpXG4gICAgICAgIHJldHVyblxuXG4gICAgYm9keSA9ICJcXG4iLmpvaW4oW1xuICAg
ICAgICAiSFkyIOaciOW6puWHuuermea1gemHj+mYiOWAvOWRiuitpiIsXG4gICAgICAgIGYi5a6e
5L6L77yae3NvY2tldC5nZXRob3N0bmFtZSgpfSIsXG4gICAgICAgIGYi572R5Y2h77yae0lOVEVS
RkFDRX0iLFxuICAgICAgICAi57uf6K6h5p2l5rqQ77ya546w5pyJIHZuU3RhdCDmlbDmja7lupPv
vIzlj6ror7siLFxuICAgICAgICAi57uf6K6h5pel5pyf5Y+j5b6E77yaVVRDIixcbiAgICAgICAg
ZiLnu5/orqHmnIjku73vvJp7a2V5fSIsXG4gICAgICAgIGYi5pWw5o2u5bqT5Yib5bu65pel5pyf
77yae2NyZWF0ZWQgb3IgXCfmnKrnn6VcJ30iLFxuICAgICAgICBmIuW9k+WJjee0r+iuoSBUWO+8
mntmbXRfYnl0ZXModHgpfSIsXG4gICAgICAgICLmnKzmrKHmlrDop6blj5HpmIjlgLzvvJoiICsg
IuOAgSIuam9pbihmInt4fSBHQiIgZm9yIHggaW4gY3Jvc3NlZCksXG4gICAgICAgICLpmIjlgLzl
jZXkvY3vvJrljYHov5vliLYgR0LvvIgxIEdCID0gMSwwMDAsMDAwLDAwMCBieXRlc++8iSIsXG4g
ICAgICAgIGYi5qOA5p+l5pe26Ze0IFVUQ++8mntkYXRldGltZS5ub3codGltZXpvbmUudXRjKS5p
c29mb3JtYXQoKX0iXG4gICAgXSlcbiAgICBzZW5kX3JlcG9ydChcbiAgICAgICAgZiJIWTIg5Ye6
56uZ5rWB6YeP5ZGK6K2m772ce2tleX3vvZx7XCcsXCcuam9pbihtYXAoc3RyLCBjcm9zc2VkKSl9
IEdCIixcbiAgICAgICAgYm9keVxuICAgIClcbiAgICBzdGF0ZVsidGhyZXNob2xkc19zZW50Il1b
a2V5XSA9IHNvcnRlZChzZW50LnVuaW9uKGNyb3NzZWQpKVxuICAgIGF0b21pY19zYXZlKHN0YXRl
KVxuICAgIGxvZ2dlci53YXJuaW5nKCLpmIjlgLzlkYrorablt7Llj5HpgIHvvJolcyBHQiIsIGNy
b3NzZWQpXG5cblxuZGVmIHJlcG9ydF9wZXJpb2RzKHN0YXRlLCBkYXlzLCBjcmVhdGVkLCBub3cp
OlxuICAgIHNlbnQgPSBzZXQoc3RhdGVbInBlcmlvZHNfc2VudCJdKVxuICAgIGluc3RhbGxfZGF0
ZSA9IGRhdGUuZnJvbWlzb2Zvcm1hdChzdGF0ZVsiaW5zdGFsbGVkX2F0Il0pXG4gICAgdG9kYXkg
PSBub3cuZGF0ZSgpXG4gICAgY3Vyc29yID0gbW9udGhfc3RhcnQoaW5zdGFsbF9kYXRlKVxuICAg
IGxhc3RfbW9udGggPSBtb250aF9zdGFydCh0b2RheSlcblxuICAgIHdoaWxlIGN1cnNvciA8PSBs
YXN0X21vbnRoOlxuICAgICAgICBsYXN0X2RheSA9IGNhbGVuZGFyLm1vbnRocmFuZ2UoY3Vyc29y
LnllYXIsIGN1cnNvci5tb250aClbMV1cbiAgICAgICAgcGVyaW9kcyA9IFtcbiAgICAgICAgICAg
IChkYXRlKGN1cnNvci55ZWFyLCBjdXJzb3IubW9udGgsIDEpLCBkYXRlKGN1cnNvci55ZWFyLCBj
dXJzb3IubW9udGgsIDEwKSksXG4gICAgICAgICAgICAoZGF0ZShjdXJzb3IueWVhciwgY3Vyc29y
Lm1vbnRoLCAxMSksIGRhdGUoY3Vyc29yLnllYXIsIGN1cnNvci5tb250aCwgMjApKSxcbiAgICAg
ICAgICAgIChkYXRlKGN1cnNvci55ZWFyLCBjdXJzb3IubW9udGgsIDIxKSwgZGF0ZShjdXJzb3Iu
eWVhciwgY3Vyc29yLm1vbnRoLCBsYXN0X2RheSkpXG4gICAgICAgIF1cblxuICAgICAgICBmb3Ig
c3RhcnQsIGVuZCBpbiBwZXJpb2RzOlxuICAgICAgICAgICAgaWYgZW5kIDwgaW5zdGFsbF9kYXRl
OlxuICAgICAgICAgICAgICAgIGNvbnRpbnVlXG4gICAgICAgICAgICAjIHZuU3RhdCBzdG9yZXMg
VVRDIGNhbGVuZGFyIGRheXM7IG5ldmVyIHNlbmQgYW4gdW5maW5pc2hlZCBkYXkuXG4gICAgICAg
ICAgICBkdWUgPSBlbmQgPCB0b2RheSBhbmQgKHRvZGF5LnRvb3JkaW5hbCgpID4gZW5kLnRvb3Jk
aW5hbCgpKzEgb3JcbiAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICBub3cudGltZSgp
LnJlcGxhY2UodHppbmZvPU5vbmUpID49IHRpbWUoMSwgMCkpXG4gICAgICAgICAgICBrZXkgPSBm
IntzdGFydC5pc29mb3JtYXQoKX1fe2VuZC5pc29mb3JtYXQoKX0iXG4gICAgICAgICAgICBpZiBu
b3QgZHVlIG9yIGtleSBpbiBzZW50OlxuICAgICAgICAgICAgICAgIGNvbnRpbnVlXG5cbiAgICAg
ICAgICAgIGRiX3N0YXJ0ID0gY3JlYXRlZCBvciAobWluKGRheXMpIGlmIGRheXMgZWxzZSBOb25l
KVxuICAgICAgICAgICAgaWYgZGJfc3RhcnQgaXMgTm9uZTpcbiAgICAgICAgICAgICAgICBsb2dn
ZXIud2FybmluZygi5oql5ZGKICVzIOaXoOazleehruWumuaVsOaNruW6k+i1t+Wni+aXpeacn++8
jOaaguS4jeWPkemAgSIsIGtleSlcbiAgICAgICAgICAgICAgICBjb250aW51ZVxuICAgICAgICAg
ICAgY292ZXJhZ2Vfc3RhcnQgPSBtYXgoc3RhcnQsIGRiX3N0YXJ0KVxuICAgICAgICAgICAgY292
ZXJhZ2VfZW5kID0gbWluKGVuZCwgdG9kYXkpXG4gICAgICAgICAgICBpZiBjb3ZlcmFnZV9zdGFy
dCA+IGNvdmVyYWdlX2VuZDpcbiAgICAgICAgICAgICAgICBjb250aW51ZVxuXG4gICAgICAgICAg
ICByb3dzID0gW1xuICAgICAgICAgICAgICAgIChkLCBpbnQocm93LmdldCgidHgiLCAwKSkpXG4g
ICAgICAgICAgICAgICAgZm9yIGQsIHJvdyBpbiBzb3J0ZWQoZGF5cy5pdGVtcygpKVxuICAgICAg
ICAgICAgICAgIGlmIGNvdmVyYWdlX3N0YXJ0IDw9IGQgPD0gY292ZXJhZ2VfZW5kXG4gICAgICAg
ICAgICBdXG4gICAgICAgICAgICBpZiBub3Qgcm93czpcbiAgICAgICAgICAgICAgICBsb2dnZXIu
d2FybmluZygi5oql5ZGKICVzIOaXoOacieaViOaXpeiusOW9le+8jOaaguS4jeWPkemAgSIsIGtl
eSlcbiAgICAgICAgICAgICAgICBjb250aW51ZVxuICAgICAgICAgICAgdG90YWwgPSBzdW0odmFs
dWUgZm9yIF8sIHZhbHVlIGluIHJvd3MpXG4gICAgICAgICAgICByeF90b3RhbCA9IHN1bShpbnQo
ZGF5c1tkXVsicngiXSkgZm9yIGQsIF8gaW4gcm93cylcbiAgICAgICAgICAgIGV4cGVjdGVkID0g
KGNvdmVyYWdlX2VuZCAtIGNvdmVyYWdlX3N0YXJ0KS5kYXlzICsgMVxuICAgICAgICAgICAgbGlu
ZXMgPSBbXG4gICAgICAgICAgICAgICAgIkhZMiDljYHml6XmtYHph4/miqXlkYoiLFxuICAgICAg
ICAgICAgICAgIGYi5a6e5L6L77yae3NvY2tldC5nZXRob3N0bmFtZSgpfSIsXG4gICAgICAgICAg
ICAgICAgZiLnvZHljaHvvJp7SU5URVJGQUNFfSIsXG4gICAgICAgICAgICAgICAgIuaVsOaNruad
pea6kO+8mueOsOaciSB2blN0YXQg5pWw5o2u5bqT77yM5Y+q6K+7IixcbiAgICAgICAgICAgICAg
ICAi57uf6K6h5pel5pyf5Y+j5b6E77yaVVRDIixcbiAgICAgICAgICAgICAgICBmIuaKpeWRiuWM
uumXtO+8mntzdGFydH0g6IezIHtlbmR9IixcbiAgICAgICAgICAgICAgICBmIuaVsOaNruW6k+WI
m+W7uuaXpeacn++8mntjcmVhdGVkIG9yIFwn5pyq55+lXCd9IixcbiAgICAgICAgICAgICAgICBm
IuWPr+eUqOimhuebluWMuumXtO+8mntjb3ZlcmFnZV9zdGFydH0g6IezIHtjb3ZlcmFnZV9lbmR9
IixcbiAgICAgICAgICAgICAgICBmIuacieiusOW9leaXpeaVsO+8mntsZW4ocm93cyl9IC8ge2V4
cGVjdGVkfSIsXG4gICAgICAgICAgICAgICAgZiLmnInorrDlvZXml6UgVFgg5ZCI6K6h77yae2Zt
dF9ieXRlcyh0b3RhbCl9IixcbiAgICAgICAgICAgICAgICBmIuacieiusOW9leaXpSBSWCDlkIjo
rqHvvJp7Zm10X2J5dGVzKHJ4X3RvdGFsKX0iLFxuICAgICAgICAgICAgICAgICLmr4/ml6UgVFjv
vIhieXRlc++8ie+8miJcbiAgICAgICAgICAgIF1cbiAgICAgICAgICAgIGxpbmVzLmV4dGVuZChm
IiAge2QuaXNvZm9ybWF0KCl9ICB7dmFsdWV9IiBmb3IgZCwgdmFsdWUgaW4gcm93cylcbiAgICAg
ICAgICAgIGlmIGNvdmVyYWdlX3N0YXJ0ID4gc3RhcnQ6XG4gICAgICAgICAgICAgICAgbGluZXMu
YXBwZW5kKFxuICAgICAgICAgICAgICAgICAgICBmIuaVsOaNrumZkOWItu+8mntzdGFydH0g6Iez
ICJcbiAgICAgICAgICAgICAgICAgICAgZiJ7ZGF0ZS5mcm9tb3JkaW5hbChjb3ZlcmFnZV9zdGFy
dC50b29yZGluYWwoKS0xKX0gIlxuICAgICAgICAgICAgICAgICAgICAi5pep5LqO5pWw5o2u5bqT
5Yib5bu65pe26Ze077yM5peg5rOV5Zue6KGl44CCIlxuICAgICAgICAgICAgICAgIClcbiAgICAg
ICAgICAgIGlmIGxlbihyb3dzKSAhPSBleHBlY3RlZDpcbiAgICAgICAgICAgICAgICBsaW5lcy5h
cHBlbmQoXG4gICAgICAgICAgICAgICAgICAgICLmlbDmja7pmZDliLbvvJrlrZjlnKjmnKrorrDl
vZXml6XmnJ/vvJvmnKrorrDlvZXml6XmnJ/msqHmnInmjInpm7bmtYHph4/orqHnrpfjgIIiXG4g
ICAgICAgICAgICAgICAgKVxuICAgICAgICAgICAgbGluZXMuYXBwZW5kKFxuICAgICAgICAgICAg
ICAgIGYi55Sf5oiQ5pe26Ze0IFVUQ++8mntkYXRldGltZS5ub3codGltZXpvbmUudXRjKS5pc29m
b3JtYXQoKX0iXG4gICAgICAgICAgICApXG4gICAgICAgICAgICBzZW5kX3JlcG9ydChcbiAgICAg
ICAgICAgICAgICBmIkhZMiDljYHml6XmtYHph4/miqXlkYrvvZx7c3RhcnR9IOiHsyB7ZW5kfSIs
XG4gICAgICAgICAgICAgICAgIlxcbiIuam9pbihsaW5lcylcbiAgICAgICAgICAgIClcbiAgICAg
ICAgICAgIHN0YXRlWyJwZXJpb2RzX3NlbnQiXS5hcHBlbmQoa2V5KVxuICAgICAgICAgICAgYXRv
bWljX3NhdmUoc3RhdGUpXG4gICAgICAgICAgICBzZW50LmFkZChrZXkpXG4gICAgICAgICAgICBs
b2dnZXIuaW5mbygi5Y2B5pel5oql5ZGK5Y+R6YCB5oiQ5Yqf77yaJXMiLCBrZXkpXG5cbiAgICAg
ICAgY3Vyc29yID0gbmV4dF9tb250aChjdXJzb3IpXG5cblxuZGVmIHJlcG9ydF9tb250aGx5KHN0
YXRlLCBtb250aHMsIGNyZWF0ZWQsIG5vdyk6XG4gICAgdG9kYXkgPSBub3cuZGF0ZSgpXG4gICAg
aW5zdGFsbF9kYXRlID0gZGF0ZS5mcm9taXNvZm9ybWF0KHN0YXRlWyJpbnN0YWxsZWRfYXQiXSlc
biAgICBjdXJzb3IgPSBtb250aF9zdGFydChpbnN0YWxsX2RhdGUpXG4gICAgc2VudCA9IHNldChz
dGF0ZVsibW9udGhseV9zZW50Il0pXG5cbiAgICB3aGlsZSBjdXJzb3IgPCBtb250aF9zdGFydCh0
b2RheSk6XG4gICAgICAgIGtleSA9IG1vbnRoX2tleShjdXJzb3IpXG4gICAgICAgIGlmIGtleSBu
b3QgaW4gc2VudDpcbiAgICAgICAgICAgIGZvbGxvd2luZyA9IG5leHRfbW9udGgoY3Vyc29yKVxu
ICAgICAgICAgICAgaWYgdG9kYXkgPT0gZm9sbG93aW5nIGFuZCBub3cudGltZSgpLnJlcGxhY2Uo
dHppbmZvPU5vbmUpIDwgdGltZSgxLCAwKTpcbiAgICAgICAgICAgICAgICBicmVha1xuICAgICAg
ICAgICAgcm93ID0gbW9udGhzLmdldChjdXJzb3IpXG4gICAgICAgICAgICBpZiByb3cgaXMgTm9u
ZTpcbiAgICAgICAgICAgICAgICBsb2dnZXIud2FybmluZygi5pyI5oqlICVzIOaaguaXoCB2blN0
YXQg5pyI5bqm6K6w5b2V77yM562J5b6F6YeN6K+VIiwga2V5KVxuICAgICAgICAgICAgZWxzZTpc
biAgICAgICAgICAgICAgICBsYXN0X2RheSA9IGNhbGVuZGFyLm1vbnRocmFuZ2UoY3Vyc29yLnll
YXIsIGN1cnNvci5tb250aClbMV1cbiAgICAgICAgICAgICAgICBjb3ZlcmFnZV9zdGFydCA9IGN1
cnNvclxuICAgICAgICAgICAgICAgIGlmIGNyZWF0ZWQgYW5kIGNyZWF0ZWQueWVhciA9PSBjdXJz
b3IueWVhciBhbmQgY3JlYXRlZC5tb250aCA9PSBjdXJzb3IubW9udGg6XG4gICAgICAgICAgICAg
ICAgICAgIGNvdmVyYWdlX3N0YXJ0ID0gbWF4KGN1cnNvciwgY3JlYXRlZClcbiAgICAgICAgICAg
ICAgICB0eCA9IGludChyb3cuZ2V0KCJ0eCIsIDApKVxuICAgICAgICAgICAgICAgIGxpbmVzID0g
W1xuICAgICAgICAgICAgICAgICAgICAiSFkyIOaciOW6pua1gemHj+axh+aAuyIsXG4gICAgICAg
ICAgICAgICAgICAgIGYi5a6e5L6L77yae3NvY2tldC5nZXRob3N0bmFtZSgpfSIsXG4gICAgICAg
ICAgICAgICAgICAgIGYi572R5Y2h77yae0lOVEVSRkFDRX0iLFxuICAgICAgICAgICAgICAgICAg
ICAi5pWw5o2u5p2l5rqQ77ya546w5pyJIHZuU3RhdCDmlbDmja7lupPvvIzlj6ror7siLFxuICAg
ICAgICAgICAgICAgICAgICAi57uf6K6h5pel5pyf5Y+j5b6E77yaVVRDIixcbiAgICAgICAgICAg
ICAgICAgICAgZiLnu5/orqHmnIjku73vvJp7a2V5fSIsXG4gICAgICAgICAgICAgICAgICAgIGYi
5pWw5o2u5bqT5Yib5bu65pel5pyf77yae2NyZWF0ZWQgb3IgXCfmnKrnn6VcJ30iLFxuICAgICAg
ICAgICAgICAgICAgICBmIuaVsOaNruimhueblui1t+Wni+aXpe+8mntjb3ZlcmFnZV9zdGFydH0i
LFxuICAgICAgICAgICAgICAgICAgICBmIuaciOW6piBUWCDlh7rnq5nlkIjorqHvvJp7Zm10X2J5
dGVzKHR4KX0iLFxuICAgICAgICAgICAgICAgICAgICBmIuaciOW6piBSWCDlhaXnq5nlkIjorqHv
vJp7Zm10X2J5dGVzKGludChyb3dbXCdyeFwnXSkpfSJcbiAgICAgICAgICAgICAgICBdXG4gICAg
ICAgICAgICAgICAgaWYgY292ZXJhZ2Vfc3RhcnQgPiBjdXJzb3I6XG4gICAgICAgICAgICAgICAg
ICAgIGxpbmVzLmFwcGVuZChcbiAgICAgICAgICAgICAgICAgICAgICAgIGYi5pWw5o2u6ZmQ5Yi2
77ya6Z2e5a6M5pW06Ieq54S25pyI77ybe2N1cnNvcn0g6IezICJcbiAgICAgICAgICAgICAgICAg
ICAgICAgIGYie2RhdGUuZnJvbW9yZGluYWwoY292ZXJhZ2Vfc3RhcnQudG9vcmRpbmFsKCktMSl9
ICJcbiAgICAgICAgICAgICAgICAgICAgICAgICLmsqHmnInmlbDmja7lupPljoblj7LjgIIiXG4g
ICAgICAgICAgICAgICAgICAgIClcbiAgICAgICAgICAgICAgICBsaW5lcy5leHRlbmQoW1xuICAg
ICAgICAgICAgICAgICAgICBmIuaciOW6pue7k+adn+aXpe+8mntkYXRlKGN1cnNvci55ZWFyLCBj
dXJzb3IubW9udGgsIGxhc3RfZGF5KX0iLFxuICAgICAgICAgICAgICAgICAgICBmIueUn+aIkOaX
tumXtCBVVEPvvJp7ZGF0ZXRpbWUubm93KHRpbWV6b25lLnV0YykuaXNvZm9ybWF0KCl9IlxuICAg
ICAgICAgICAgICAgIF0pXG4gICAgICAgICAgICAgICAgc2VuZF9yZXBvcnQoZiJIWTIg5pyI5bqm
5rWB6YeP5rGH5oC7772ce2tleX0iLCAiXFxuIi5qb2luKGxpbmVzKSlcbiAgICAgICAgICAgICAg
ICBzdGF0ZVsibW9udGhseV9zZW50Il0uYXBwZW5kKGtleSlcbiAgICAgICAgICAgICAgICBhdG9t
aWNfc2F2ZShzdGF0ZSlcbiAgICAgICAgICAgICAgICBzZW50LmFkZChrZXkpXG4gICAgICAgICAg
ICAgICAgbG9nZ2VyLmluZm8oIuaciOW6puaKpeWRiuWPkemAgeaIkOWKn++8miVzIiwga2V5KVxu
ICAgICAgICBjdXJzb3IgPSBuZXh0X21vbnRoKGN1cnNvcilcblxuXG5kZWYgc2VuZF90ZXN0KG1v
bnRocywgZGF5cywgdG9kYXksIGNyZWF0ZWQpOlxuICAgIHR4ID0gY3VycmVudF9tb250aF90eCht
b250aHMsIHRvZGF5KVxuICAgIHRvZGF5X3R4ID0gaW50KGRheXMuZ2V0KHRvZGF5LCB7fSkuZ2V0
KCJ0eCIsIDApKVxuICAgIGJvZHkgPSAiXFxuIi5qb2luKFtcbiAgICAgICAgIkhZMiDmtYHph4/m
iqXlkYrns7vnu5/mraPlvI/pk77ot6/mtYvor5XjgIIiLFxuICAgICAgICBmIuWunuS+i++8mntz
b2NrZXQuZ2V0aG9zdG5hbWUoKX0iLFxuICAgICAgICBmIue9keWNoe+8mntJTlRFUkZBQ0V9Iixc
biAgICAgICAgZiLlvZPliY3mnIjku73vvJp7bW9udGhfa2V5KHRvZGF5KX0iLFxuICAgICAgICBm
IuaVsOaNruW6k+WIm+W7uuaXpeacn++8mntjcmVhdGVkIG9yIFwn5pyq55+lXCd9IixcbiAgICAg
ICAgZiLmnKzmnIjntK/orqEgVFjvvJp7Zm10X2J5dGVzKHR4KX0iLFxuICAgICAgICBmIuacrOac
iOe0r+iuoSBSWO+8mntmbXRfYnl0ZXMoaW50KG1vbnRoc1ttb250aF9zdGFydCh0b2RheSldW1wn
cnhcJ10pKX0iLFxuICAgICAgICBmIuS7iuaXpSBUWO+8mntmbXRfYnl0ZXModG9kYXlfdHgpfSIs
XG4gICAgICAgICLmlbDmja7mnaXmupDvvJrnjrDmnIkgdm5TdGF0IOaVsOaNruW6k++8jOWPquiv
u+OAgiIsXG4gICAgICAgICLnu5/orqHml6XmnJ/lj6PlvoTvvJpVVEPjgIIiLFxuICAgICAgICAi
55Sx5q2j5byP5oql5ZGK56iL5bqP6YCa6L+HIENsb3VkZmxhcmUgUkVTVCBBUEkg5Y+R6YCB44CC
IixcbiAgICAgICAgZiLmtYvor5Xml7bpl7QgVVRD77yae2RhdGV0aW1lLm5vdyh0aW1lem9uZS51
dGMpLmlzb2Zvcm1hdCgpfSJcbiAgICBdKVxuICAgIHNlbmRfcmVwb3J0KFxuICAgICAgICBmIkhZ
MiBUcmFmZmljIE1vbml0b3LvvZzmraPlvI/miqXlkYrpk77ot6/mtYvor5XvvZx7c29ja2V0Lmdl
dGhvc3RuYW1lKCl9IixcbiAgICAgICAgYm9keVxuICAgIClcblxuXG5kZWYgbWFpbigpOlxuICAg
IGlmIG9zLmdldGV1aWQoKSAhPSAwOlxuICAgICAgICByYWlzZSBSdW50aW1lRXJyb3IoIuW/hemh
u+S7pSByb290IOi6q+S7vei/kOihjCIpXG4gICAgaWYgbGVuKHN5cy5hcmd2KSAhPSAyIG9yIHN5
cy5hcmd2WzFdIG5vdCBpbiB7InJ1biIsICJ0ZXN0In06XG4gICAgICAgIHJhaXNlIFJ1bnRpbWVF
cnJvcigi55So5rOV77yaaHkyLXRyYWZmaWMtcmVwb3J0LnB5IHtydW58dGVzdH0iKVxuXG4gICAg
aWYgc3VicHJvY2Vzcy5jaGVja19vdXRwdXQoWyJ0aW1lZGF0ZWN0bCIsICJzaG93IiwgIi1wIiwg
IlRpbWV6b25lIiwgIi0tdmFsdWUiXSwgdGV4dD1UcnVlKS5zdHJpcCgpIG5vdCBpbiB7IlVUQyIs
ICJFdGMvVVRDIn06XG4gICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigi57O757uf5pe25Yy66Z2e
IFVUQ++8jOWBnOatouS7pemBv+WFjemUmeivr+e7n+iuoe+8m+S4jeS8muS/ruaUueaXtuWMuiIp
XG4gICAgc2V0dXBfbG9nZ2luZygpXG4gICAgTE9DS19GSUxFLnBhcmVudC5ta2RpcihwYXJlbnRz
PVRydWUsIGV4aXN0X29rPVRydWUpXG4gICAgd2l0aCBMT0NLX0ZJTEUub3BlbigidyIpIGFzIGxv
Y2s6XG4gICAgICAgIGZjbnRsLmZsb2NrKGxvY2ssIGZjbnRsLkxPQ0tfRVgpXG4gICAgICAgIHN0
YXRlID0gbG9hZF9zdGF0ZSgpXG4gICAgICAgIG5vdyA9IGRhdGV0aW1lLm5vdyh0aW1lem9uZS51
dGMpXG4gICAgICAgIHRvZGF5ID0gbm93LmRhdGUoKVxuICAgICAgICBtb250aHMsIGRheXMsIGNy
ZWF0ZWQgPSBsb2FkX2RhdGEoKVxuXG4gICAgICAgIGlmIHN5cy5hcmd2WzFdID09ICJ0ZXN0Ijpc
biAgICAgICAgICAgIHNlbmRfdGVzdChtb250aHMsIGRheXMsIHRvZGF5LCBjcmVhdGVkKVxuICAg
ICAgICBlbHNlOlxuICAgICAgICAgICAgY2hlY2tfdGhyZXNob2xkcyhzdGF0ZSwgbW9udGhzLCB0
b2RheSwgY3JlYXRlZClcbiAgICAgICAgICAgIHJlcG9ydF9wZXJpb2RzKHN0YXRlLCBkYXlzLCBj
cmVhdGVkLCBub3cpXG4gICAgICAgICAgICByZXBvcnRfbW9udGhseShzdGF0ZSwgbW9udGhzLCBj
cmVhdGVkLCBub3cpXG5cbiAgICAgICAgbG9nZ2VyLmluZm8oIuaJp+ihjOWujOaIkO+8mm1vZGU9
JXMiLCBzeXMuYXJndlsxXSlcblxuXG5pZiBfX25hbWVfXyA9PSAiX19tYWluX18iOlxuICAgIHRy
eTpcbiAgICAgICAgbWFpbigpXG4gICAgZXhjZXB0IEV4Y2VwdGlvbiBhcyBleGM6XG4gICAgICAg
IGlmIG5vdCBsb2dnZXIuaGFuZGxlcnM6XG4gICAgICAgICAgICBzZXR1cF9sb2dnaW5nKClcbiAg
ICAgICAgbG9nZ2VyLmVycm9yKCLmiafooYzlpLHotKXvvJolczogJXMiLCB0eXBlKGV4YykuX19u
YW1lX18sIHN0cihleGMpIGlmIGlzaW5zdGFuY2UoZXhjLCBSdW50aW1lRXJyb3IpIGVsc2UgIuaj
gOafpeacrOacuumFjee9ruWPiuezu+e7n+aXpeW/lyIpXG4gICAgICAgIHN5cy5leGl0KDEpXG4n
Ck1BSUxfREVGQVVMVFMgPSAoJycsICcnLCAnJykKTU9OX1NFUlZJQ0VfVEVYVCA9ICcnJ1tVbml0
XQpEZXNjcmlwdGlvbj1IWTIgVHJhZmZpYyBNb25pdG9yIGFuZCBFbWFpbCBSZXBvcnRzCldhbnRz
PW5ldHdvcmstb25saW5lLnRhcmdldCB2bnN0YXQuc2VydmljZQpBZnRlcj1uZXR3b3JrLW9ubGlu
ZS50YXJnZXQgdm5zdGF0LnNlcnZpY2UKW1NlcnZpY2VdClR5cGU9b25lc2hvdApVc2VyPXJvb3QK
R3JvdXA9cm9vdApVTWFzaz0wMDc3CkVudmlyb25tZW50PVBZVEhPTlVOQlVGRkVSRUQ9MQpFeGVj
U3RhcnQ9L3Vzci9iaW4vcHl0aG9uMyAvdXNyL2xvY2FsL3NiaW4vaHkyLXRyYWZmaWMtcmVwb3J0
LnB5IHJ1bgpOb05ld1ByaXZpbGVnZXM9dHJ1ZQpQcml2YXRlVG1wPXRydWUKUHJvdGVjdFN5c3Rl
bT1mdWxsClByb3RlY3RIb21lPXRydWUKVGltZW91dFN0YXJ0U2VjPTMwMAonJycKTU9OX1RJTUVS
X1RFWFQgPSAnJydbVW5pdF0KRGVzY3JpcHRpb249SG91cmx5IEhZMiBUcmFmZmljIE1vbml0b3Jp
bmcgU2NoZWR1bGUKW1RpbWVyXQpPbkNhbGVuZGFyPSotKi0qICo6MDA6MDAgVVRDClBlcnNpc3Rl
bnQ9dHJ1ZQpBY2N1cmFjeVNlYz0xbWluClVuaXQ9aHkyLXRyYWZmaWMtbW9uaXRvci5zZXJ2aWNl
CltJbnN0YWxsXQpXYW50ZWRCeT10aW1lcnMudGFyZ2V0CicnJwoKZGVmIG1vbml0b3JfcmVuZGVy
KGlkZW50LGxhYmVsKToKICAgIHF1b3RhLHRocmVzaG9sZHM9KDEwMDAwLCg2MDAwLDgwMDAsOTAw
MCkpIGlmIFBST0ZJTEU9PSdvY2knIGVsc2UgKDIwMCwoMTAwLDE1MCwxODApKQogICAgZGlzY2xh
aW1lcj0oJzEwIFRCIOS4uiBPQ0kg6LSm5Y+357qn5YWs572R5Ye656uZ5YWN6LS56aKd5bqm5Y+C
6ICD77yb6ZyA5qC45a+56LSm5Y2V5Y+K5YW25LuW5a6e5L6L44CCJyBpZiBQUk9GSUxFPT0nb2Np
JyBlbHNlICcyMDAgR0Ig5Li6IEdDUCBTdGFuZGFyZCBUaWVyIOaciOW6puWPguiAg++8jOWPr+iD
vei3qOmhueebruWFseS6q++8m+W/hemhu+aguOWvuee9kee7nOWxgue6p+OAgVNLVeOAgeWMuuWf
n+WSjOi0puWNle+8jOS4jeaYr+avj+WPsOWunuS+i+eLrOS6q+mineW6puOAgicpKycg5pys5py6
572R5Y2hIFRYIOWQq+mdnuiuoei0uea1gemHj++8jOS4jeiDveabv+S7o+S6kei0puWNle+8m+WR
iuitpuS4jeaYr+ehrOaAp+i0ueeUqOS4iumZkOOAgicKICAgIHZhbHVlcz17J0FDQ09VTlRfSUQn
Ok1BSUxfREVGQVVMVFNbMF0sJ1NFTkRFUic6TUFJTF9ERUZBVUxUU1sxXSwnUkVDSVBJRU5UJzpN
QUlMX0RFRkFVTFRTWzJdLCdJTlRFUkZBQ0UnOmlkZW50WydpZmFjZSddLCdMQUJFTCc6bGFiZWws
J1FVT1RBJzpxdW90YSwnVEhSRVNIT0xEUyc6dGhyZXNob2xkcywnRElTQ0xBSU1FUic6ZGlzY2xh
aW1lcn0KICAgIHRleHQ9TU9OSVRPUl9URU1QTEFURQogICAgZm9yIGssdiBpbiB2YWx1ZXMuaXRl
bXMoKTogdGV4dD10ZXh0LnJlcGxhY2UoJ19fJytrKydfXycscmVwcih2KSkKICAgIGNvbXBpbGUo
dGV4dCwnaHkyLXRyYWZmaWMtcmVwb3J0LnB5JywnZXhlYycpCiAgICByZXR1cm4ge01PTklUT1I6
KHRleHQsMG83NTUpLE1PTl9TRVJWSUNFOihNT05fU0VSVklDRV9URVhULDBvNjQ0KSxNT05fVElN
RVI6KE1PTl9USU1FUl9URVhULDBvNjQ0KX0KCmRlZiBtb25pdG9yX3ByZWZsaWdodChpZGVudCxs
YWJlbCk6CiAgICBmaWxlcz1tb25pdG9yX3JlbmRlcihpZGVudCxsYWJlbCkKICAgIGZvciBwLCh0
ZXh0LG1vZGUpIGluIGZpbGVzLml0ZW1zKCk6CiAgICAgICAgaWYgcC5leGlzdHMoKSBvciBwLmlz
X3N5bWxpbmsoKToKICAgICAgICAgICAgaWYgbm90IHJlZ3VsYXIocCkgb3IgcC5zdGF0KCkuc3Rf
dWlkIT0wIG9yIHAucmVhZF9ieXRlcygpIT10ZXh0LmVuY29kZSgpIG9yIHN0YXQuU19JTU9ERShw
LnN0YXQoKS5zdF9tb2RlKSE9bW9kZTogZmFpbChmJ0V4aXN0aW5nIG5vbi1SNSBtb25pdG9yIGZp
bGU6IHtwfS4gUHJlc2VydmUgZXhpc3RpbmcgdmVyc2lvbjsgcmV2aWV3IG1pZ3JhdGlvbiBzZXBh
cmF0ZWx5LicpCiAgICBmb3IgcCBpbiAoVE9LRU4ucGFyZW50LFNUQVRFX0RJUik6CiAgICAgICAg
aWYgcC5leGlzdHMoKSBvciBwLmlzX3N5bWxpbmsoKToKICAgICAgICAgICAgaWYgcC5pc19zeW1s
aW5rKCkgb3Igbm90IHAuaXNfZGlyKCkgb3IgcC5zdGF0KCkuc3RfdWlkIT0wIG9yIHN0YXQuU19J
TU9ERShwLnN0YXQoKS5zdF9tb2RlKSE9MG83MDA6IGZhaWwoZidVbmV4cGVjdGVkIG1vbml0b3Ig
ZGlyZWN0b3J5OiB7cH0nKQogICAgaWYgVE9LRU4uZXhpc3RzKCkgb3IgVE9LRU4uaXNfc3ltbGlu
aygpOiBjaGVja190b2tlbihUT0tFTikKICAgIHN0YXRlPVNUQVRFX0RJUi8nc3RhdGUuanNvbicK
ICAgIGlmIHN0YXRlLmV4aXN0cygpIG9yIHN0YXRlLmlzX3N5bWxpbmsoKToKICAgICAgICBkYXRh
PWpyZWFkKHN0YXRlKQogICAgICAgIGlmIGRhdGEuZ2V0KCdzY2hlbWEnKSE9MTogZmFpbCgnVW5r
bm93biBleGlzdGluZyBtb25pdG9yIHN0YXRlIHNjaGVtYScpCiAgICByZXR1cm4gZmlsZXMKCmRl
ZiBjaGVja190b2tlbihwKToKICAgIGlmIG5vdCByZWd1bGFyKHApIG9yIHAuc3RhdCgpLnN0X3Vp
ZCE9MCBvciBzdGF0LlNfSU1PREUocC5zdGF0KCkuc3RfbW9kZSkhPTBvNjAwOiBmYWlsKCdUb2tl
biBtdXN0IGJlIGEgcmVndWxhciByb290LW93bmVkIDA2MDAgZmlsZScpCiAgICBzPXAucmVhZF90
ZXh0KCkuc3RyaXAoKQogICAgaWYgbm90IHMgb3IgYW55KGMuaXNzcGFjZSgpIGZvciBjIGluIHMp
OiBmYWlsKCdUb2tlbiBlbXB0eS9pbnZhbGlkJykKICAgIHJldHVybiBzCgpkZWYgcHJvdmlzaW9u
X3Rva2VuKGEpOgogICAgaWYgVE9LRU4uZXhpc3RzKCk6Y2hlY2tfdG9rZW4oVE9LRU4pOyByZXR1
cm4KICAgIGlmIGEudG9rZW5fZmlsZTogc2VjcmV0PWNoZWNrX3Rva2VuKFBhdGgoYS50b2tlbl9m
aWxlKSkKICAgIGVsc2U6CiAgICAgICAgIyBOZXZlciBmYWxsIGJhY2sgdG8gZWNob2luZyBpbnB1
dCBpZiBubyByZWFsIHRlcm1pbmFsIGlzIGF2YWlsYWJsZS4KICAgICAgICB0cnk6CiAgICAgICAg
ICAgIHdpdGggb3BlbignL2Rldi90dHknLCd3JykgYXMgdHR5OgogICAgICAgICAgICAgICAgaWYg
bm90IG9zLmlzYXR0eSh0dHkuZmlsZW5vKCkpOmZhaWwoJ05vIHRlcm1pbmFsIGZvciBoaWRkZW4g
dG9rZW4gaW5wdXQnKQogICAgICAgICAgICAgICAgaW1wb3J0IHdhcm5pbmdzCiAgICAgICAgICAg
ICAgICB3aXRoIHdhcm5pbmdzLmNhdGNoX3dhcm5pbmdzKCk6CiAgICAgICAgICAgICAgICAgICAg
d2FybmluZ3Muc2ltcGxlZmlsdGVyKCdlcnJvcicsIGdldHBhc3MuR2V0UGFzc1dhcm5pbmcpCiAg
ICAgICAgICAgICAgICAgICAgc2VjcmV0PWdldHBhc3MuZ2V0cGFzcygnUGFzdGUgZXhpc3Rpbmcg
Q2xvdWRmbGFyZSBFbWFpbCBTZW5kaW5nIEFQSSBUb2tlbiAoaGlkZGVuKTogJyxzdHJlYW09dHR5
KS5zdHJpcCgpCiAgICAgICAgZXhjZXB0IChPU0Vycm9yLEVPRkVycm9yKTpmYWlsKCdObyBUVFk6
IHByb3Zpc2lvbiByb290LW93bmVkIDA2MDAgdG9rZW4gZmlsZSwgdGhlbiByZXJ1biB3aXRoIC0t
dG9rZW4tZmlsZScpCiAgICBpZiBub3Qgc2VjcmV0IG9yIGFueShjLmlzc3BhY2UoKSBmb3IgYyBp
biBzZWNyZXQpOmZhaWwoJ0ludmFsaWQgdG9rZW4nKQogICAgYXRvbWljKFRPS0VOLHNlY3JldCsn
XG4nKTsgZGVsIHNlY3JldAoKZGVmIHZuc3RhdF9zYW1wbGUoaWZhY2UpOgogICAgcD1jbWQoJ3Zu
c3RhdCcsJy0tanNvbicsJ20nLCcyNScsJy1pJyxpZmFjZSxjaGVjaz1GYWxzZSx0aW1lb3V0PTMw
KQogICAgaWYgcC5yZXR1cm5jb2RlOnJldHVybiBGYWxzZQogICAgdHJ5OgogICAgICAgIGRvYz1q
c29uLmxvYWRzKHAuc3Rkb3V0KTsgaT1uZXh0KHggZm9yIHggaW4gZG9jWydpbnRlcmZhY2VzJ10g
aWYgeFsnbmFtZSddPT1pZmFjZSk7IG5vdz1kdC5kYXRldGltZS5ub3coZHQudGltZXpvbmUudXRj
KQogICAgICAgIHJldHVybiBzdHIoZG9jWydqc29udmVyc2lvbiddKT09JzInIGFuZCAtMTIwPD1u
b3cudGltZXN0YW1wKCktaW50KGlbJ3VwZGF0ZWQnXVsndGltZXN0YW1wJ10pPD0xMjAwIGFuZCBh
bnkoclsnZGF0ZSddWyd5ZWFyJ109PW5vdy55ZWFyIGFuZCByWydkYXRlJ11bJ21vbnRoJ109PW5v
dy5tb250aCBhbmQgaXNpbnN0YW5jZShyLmdldCgndHgnKSxpbnQpIGFuZCBpc2luc3RhbmNlKHIu
Z2V0KCdyeCcpLGludCkgZm9yIHIgaW4gaVsndHJhZmZpYyddWydtb250aCddKQogICAgZXhjZXB0
IChLZXlFcnJvcixWYWx1ZUVycm9yLFR5cGVFcnJvcixTdG9wSXRlcmF0aW9uKTpyZXR1cm4gRmFs
c2UKCmRlZiBtb25pdG9yX2luc3RhbGwoYSxpZGVudCxsYWJlbCxmaWxlcyk6CiAgICBzdGFnZSgn
dm5zdGF0JykKICAgIGlmIG5vdCBzaHV0aWwud2hpY2goJ3Zuc3RhdCcpOmFwdCgndm5zdGF0JykK
ICAgIGNtZCgnc3lzdGVtY3RsJywnZW5hYmxlJywnLS1ub3cnLCd2bnN0YXQuc2VydmljZScsdGlt
ZW91dD02MCkKICAgICMgLS1kYmlmbGlzdCAxIGlzIG1hY2hpbmUtcmVhZGFibGUsIHdoaXRlc3Bh
Y2Utc2VwYXJhdGVkIGludGVyZmFjZSBuYW1lcy4KICAgIGxpc3RlZD1vdXQoJ3Zuc3RhdCcsJy0t
ZGJpZmxpc3QnLCcxJykuc3BsaXQoKQogICAgaWYgaWRlbnRbJ2lmYWNlJ10gbm90IGluIGxpc3Rl
ZDoKICAgICAgICBjbWQoJ3Zuc3RhdCcsJy0tYWRkJywnLWknLGlkZW50WydpZmFjZSddLGNoZWNr
PUZhbHNlKQogICAgICAgIGlmIGlkZW50WydpZmFjZSddIG5vdCBpbiBvdXQoJ3Zuc3RhdCcsJy0t
ZGJpZmxpc3QnLCcxJykuc3BsaXQoKTpmYWlsKCd2blN0YXQgaW50ZXJmYWNlIG5vdCByZWdpc3Rl
cmVkJykKICAgIGZvciBuIGluIHJhbmdlKDYxKToKICAgICAgICBpZiB2bnN0YXRfc2FtcGxlKGlk
ZW50WydpZmFjZSddKTpicmVhawogICAgICAgIGlmIG4lNj09MDpyZWNvcmQoJ1dBSVQnLCd2blN0
YXQgaW5pdGlhbCBkYXRhIHVwZGF0ZTsgbm8gZGF0YWJhc2UgcmVzZXQnKTsgY21kKCdjdXJsJywn
LTQnLCctLW5vcHJveHknLCcqJywnLWZzUycsJy0tbWF4LXRpbWUnLCc1JywnLW8nLCcvZGV2L251
bGwnLCdodHRwczovL3d3dy5nb29nbGUuY29tL2dlbmVyYXRlXzIwNCcsdGltZW91dD03LGNoZWNr
PUZhbHNlKQogICAgICAgIGlmIG48NjA6dGltZS5zbGVlcCgxMCkKICAgIGVsc2U6ZmFpbCgndm5T
dGF0IGhhcyBubyBmcmVzaCBjdXJyZW50LW1vbnRoIGRhdGE7IEhZMiByZXRhaW5lZDsgcmVydW4n
KQogICAgaWYgbm90IGFjdGl2ZSgndm5zdGF0LnNlcnZpY2UnKSBvciBub3QgZW5hYmxlZCgndm5z
dGF0LnNlcnZpY2UnKTpmYWlsKCd2blN0YXQgc2VydmljZSBub3QgYWN0aXZlL2VuYWJsZWQnKQog
ICAgcmVjb3JkKCdQQVNTJywnRXhpc3RpbmcvZGVmYXVsdCBOSUMgdm5TdGF0IEpTT04gdjIgaGFz
IGZyZXNoIGN1cnJlbnQtbW9udGggY291bnRlcnMnKQogICAgc3RhZ2UoJ21vbml0b3JfZmlsZXMn
KQogICAgcHJpdmF0ZV9kaXIoVE9LRU4ucGFyZW50KTsgcHJpdmF0ZV9kaXIoU1RBVEVfRElSKTsg
cHJvdmlzaW9uX3Rva2VuKGEpCiAgICAjIFJlY2hlY2sgYWxsIGRlc3RpbmF0aW9ucyBpbW1lZGlh
dGVseSBiZWZvcmUgd3JpdGluZy4KICAgIG1vbml0b3JfcHJlZmxpZ2h0KGlkZW50LGxhYmVsKQog
ICAgZm9yIHAsKHRleHQsbW9kZSkgaW4gZmlsZXMuaXRlbXMoKToKICAgICAgICBpZiBub3QgcC5l
eGlzdHMoKTogYXRvbWljKHAsdGV4dCxtb2RlKQogICAgICAgIGlmIHAucmVhZF9ieXRlcygpIT10
ZXh0LmVuY29kZSgpOmZhaWwoJ01vbml0b3IgcGVyc2lzdGVuY2UgcmVhZGJhY2sgbWlzbWF0Y2gn
KQogICAgY21kKCdzeXN0ZW1kLWFuYWx5emUnLCd2ZXJpZnknLE1PTl9TRVJWSUNFLE1PTl9USU1F
Uix0aW1lb3V0PTYwKQogICAgY21kKCdzeXN0ZW1jdGwnLCdkYWVtb24tcmVsb2FkJyx0aW1lb3V0
PTYwKQogICAgc3RhZ2UoJ21vbml0b3JfZW1haWwnKQogICAgdGVzdG1hcms9U1RBVEVfRElSLydy
NS10ZXN0LWFjY2VwdGVkLmpzb24nCiAgICB0ZXN0YmluZGluZz17J2lkJzppZGVudFsnaWQnXSwn
cHJvZmlsZSc6UFJPRklMRSwncHJvZ3JhbV9zaGEyNTYnOnNoYShNT05JVE9SKX0KICAgIGlmIHRl
c3RtYXJrLmV4aXN0cygpIG9yIHRlc3RtYXJrLmlzX3N5bWxpbmsoKToKICAgICAgICBpZiBqcmVh
ZCh0ZXN0bWFyaykhPXRlc3RiaW5kaW5nOmZhaWwoJ0V4aXN0aW5nIHRlc3QgcmVjZWlwdCBkaWZm
ZXJzOyByZXZpZXcgbWFudWFsbHknKQogICAgICAgIHJlY29yZCgnTk9fQ0hBTkdFJywnUHJldmlv
dXMgdGVzdCBBUEkgYWNjZXB0ZWQ7IG5vdCByZXNlbmRpbmcgYXV0b21hdGljYWxseScpCiAgICBl
bHNlOgogICAgICAgIHA9Y21kKCcvdXNyL2Jpbi9weXRob24zJyxNT05JVE9SLCd0ZXN0Jyx0aW1l
b3V0PTEyMCxjaGVjaz1GYWxzZSkKICAgICAgICBpZiBwLnJldHVybmNvZGU6ZmFpbCgnT2ZmaWNp
YWwgcmVwb3J0IHByb2dyYW0gZW1haWwgdGVzdCBmYWlsZWQ7IGluc3BlY3QgL3Zhci9sb2cvaHky
LXRyYWZmaWMtbW9uaXRvci5sb2csIHByZXNlcnZlIEhZMiBhbmQgdm5TdGF0JykKICAgICAgICBq
d3JpdGUodGVzdG1hcmssdGVzdGJpbmRpbmcpOyByZWNvcmQoJ1BBU1MnLCdDbG91ZGZsYXJlIGFj
Y2VwdGVkIHRlc3QgZW1haWw7IEdtYWlsIGRlbGl2ZXJ5IG5vdCB5ZXQgdmVyaWZpZWQnKQogICAg
c3RhZ2UoJ21vbml0b3JfdGltZXInKQogICAgY21kKCdzeXN0ZW1jdGwnLCdlbmFibGUnLCctLW5v
dycsJ2h5Mi10cmFmZmljLW1vbml0b3IudGltZXInLHRpbWVvdXQ9NjApCiAgICBjbWQoJ3N5c3Rl
bWN0bCcsJ3N0YXJ0JywnaHkyLXRyYWZmaWMtbW9uaXRvci5zZXJ2aWNlJyx0aW1lb3V0PTMyMCkK
ICAgIGlmIG91dCgnc3lzdGVtY3RsJywnc2hvdycsJy1wJywnUmVzdWx0JywnLS12YWx1ZScsJ2h5
Mi10cmFmZmljLW1vbml0b3Iuc2VydmljZScpIT0nc3VjY2Vzcyc6ZmFpbCgnU2NoZWR1bGVkIHBy
b2dyYW0gbWFudWFsIGludm9jYXRpb24gZmFpbGVkJykKICAgIGlmIG5vdCBhY3RpdmUoJ2h5Mi10
cmFmZmljLW1vbml0b3IudGltZXInKSBvciBub3QgZW5hYmxlZCgnaHkyLXRyYWZmaWMtbW9uaXRv
ci50aW1lcicpOmZhaWwoJ01vbml0b3IgdGltZXIgbm90IGFjdGl2ZS9lbmFibGVkJykKICAgIGlm
IG5vdCBsaXN0ZW5lcl9vaygpIG9yIG5vdCBhY3RpdmUoJ3NzaC5zZXJ2aWNlJyk6ZmFpbCgnSFky
L1NTSCBmaW5hbCBzdGF0ZSB2ZXJpZmljYXRpb24gZmFpbGVkJykKICAgIGNoZWNrX3NzaCgpCiAg
ICBpZiBub3QgZW5hYmxlZChTRVJWSUNFKTpmYWlsKCdIWTIgc2VydmljZSBub3QgZW5hYmxlZDsg
cmV2aWV3IG1hbnVhbGx5JykKICAgIHJlY29yZCgnUEFTUycsJ1RpbWVyIGFjdGl2ZS9lbmFibGVk
IGFuZCBzZXJ2aWNlIG1hbnVhbCBydW4gc3VjY2Vzc2Z1bDsgYXV0b21hdGljIHRpbWVyIGZpcmUg
cGVuZGluZycpCiAgICBqd3JpdGUoQ09NUExFVEUseydpZCc6aWRlbnRbJ2lkJ10sJ3Byb2ZpbGUn
OlBST0ZJTEUsJ2xhYmVsJzpsYWJlbCwnaWZhY2UnOmlkZW50WydpZmFjZSddLCdjb25maWdfc2hh
MjU2JzpzaGEoQ0ZHKSwnbW9uaXRvcl9zaGEyNTYnOnNoYShNT05JVE9SKSwnZW1haWwnOidBUElf
QUNDRVBURURfTk9UX0dNQUlMX1ZFUklGSUVEJywnZXh0ZXJuYWxfY2xpZW50JzonTk9UX1RFU1RF
RCcsJ3RpbWVyX25hdHVyYWxfZmlyZSc6J05PVF9URVNURUQnLCdyZWJvb3QnOidOT1RfVEVTVEVE
J30pCgpkZWYgY2hlY2tfc3NoKCk6CiAgICBzdGFnZSgnc3NoX2d1YXJkJykKICAgIGlmIG5vdCBh
Y3RpdmUoJ3NzaC5zZXJ2aWNlJyk6ZmFpbCgnU1NIIGluYWN0aXZlJykKICAgICMgUmVwb3J0IGVm
ZmVjdGl2ZSBzZWN1cml0eSBvbmx5LiBObyBzc2hkX2NvbmZpZy9rZXkvcG9ydCBjaGFuZ2VzLgog
ICAgcD1jbWQoJ3NzaGQnLCctVCcsY2hlY2s9RmFsc2UpCiAgICBpZiBwLnJldHVybmNvZGU6ZmFp
bCgnc3NoZCBlZmZlY3RpdmUgY29uZmlndXJhdGlvbiBjYW5ub3QgYmUgcmVhZCcpCiAgICBsaW5l
cz1beCBmb3IgeCBpbiBwLnN0ZG91dC5zcGxpdGxpbmVzKCkgaWYgeC5zcGxpdCgnICcsMSlbMF0g
aW4geydwb3J0JywncGVybWl0cm9vdGxvZ2luJywncHVia2V5YXV0aGVudGljYXRpb24nLCdwYXNz
d29yZGF1dGhlbnRpY2F0aW9uJ31dCiAgICByZWNvcmQoJ1JFQURfT05MWScsJzsgJy5qb2luKGxp
bmVzKSkKICAgIGlmICdwdWJrZXlhdXRoZW50aWNhdGlvbiB5ZXMnIG5vdCBpbiBsaW5lczpmYWls
KCdFeGlzdGluZyBTU0ggcHVibGljLWtleSBhdXRoIGRpc2FibGVkOyByZXZpZXcgbWFudWFsbHkn
KQoKZGVmIG1haW4oKToKICAgIGdsb2JhbCBMT0cKICAgIHBhcnNlcj1hcmdwYXJzZS5Bcmd1bWVu
dFBhcnNlcihkZXNjcmlwdGlvbj1mJ0hZMiBSNSB7UFJPRklMRS51cHBlcigpfSBpbnRlZ3JhdGVk
IGNhbmRpZGF0ZSAocGxhbiBieSBkZWZhdWx0OyBubyBjbG91ZCBBUEkgd3JpdGVzKScpCiAgICBw
YXJzZXIuYWRkX2FyZ3VtZW50KCctLW1vZGUnLGNob2ljZXM9KCdmcmVzaCcsJ3JlcGFpcicpLHJl
cXVpcmVkPUZhbHNlKQogICAgcGFyc2VyLmFkZF9hcmd1bWVudCgnLS1leHBlY3RlZC1pcCcpOyBw
YXJzZXIuYWRkX2FyZ3VtZW50KCctLWluc3RhbmNlLWlkJyk7IHBhcnNlci5hZGRfYXJndW1lbnQo
Jy0tbGFiZWwnKQogICAgcGFyc2VyLmFkZF9hcmd1bWVudCgnLS1hcHBseScsYWN0aW9uPSdzdG9y
ZV90cnVlJyk7IHBhcnNlci5hZGRfYXJndW1lbnQoJy0tY29uZmlybS1jbG91ZC1pbmdyZXNzJyxh
Y3Rpb249J3N0b3JlX3RydWUnLGhlbHA9J0FkbWluaXN0cmF0b3IgdmVyaWZpZWQgVURQNDQzIGNs
b3VkIGluZ3Jlc3Mgb24gdGFyZ2V0IFZNOyBubyBjbG91ZCBmaXJld2FsbCB3cml0ZXMnKQogICAg
cGFyc2VyLmFkZF9hcmd1bWVudCgnLS10b2tlbi1maWxlJyxoZWxwPSdPcHRpb25hbCBleGlzdGlu
ZyByb290LW93bmVkIDA2MDAgdG9rZW4gZmlsZSBvbiBUQVJHRVQgaG9zdCAobm90IHRva2VuIHZh
bHVlKScpCiAgICBwYXJzZXIuYWRkX2FyZ3VtZW50KCctLWxvZ3MnLGFjdGlvbj0nc3RvcmVfdHJ1
ZScsaGVscD0nU2hvdyBwYXRoIG9mIGxhdGVzdCBSNSBydW4nKQogICAgYT1wYXJzZXIucGFyc2Vf
YXJncygpCiAgICBpZiBhLmFwcGx5IGFuZCBub3QgYWxsKE1BSUxfREVGQVVMVFMpOmZhaWwoJ1B1
YmxpYyBlZGl0aW9uOiB1c2UgY29udHJvbGxlciB3aXRoIHlvdXIgb3duIENsb3VkZmxhcmUgbWFp
bCBzZXR0aW5ncycpCiAgICBpZiBvcy5nZXRldWlkKCkhPTA6ZmFpbCgnVXNlIHN1ZG87IG5vIHJv
b3QgU1NIIGxvZ2luIHJlcXVpcmVkJykKICAgIGlmIGEubG9nczoKICAgICAgICBiYXNlPVBhdGgo
Jy92YXIvbG9nL2h5Mi1kZXBsb3kvcjUnKQogICAgICAgIGlmIG5vdCBiYXNlLmlzX2RpcigpOiBw
cmludCgnTm8gUjUgbG9ncycpO3JldHVybgogICAgICAgIHBhdGhzPXNvcnRlZChwIGZvciBwIGlu
IGJhc2UuaXRlcmRpcigpIGlmIHAuaXNfZGlyKCkgYW5kIG5vdCBwLmlzX3N5bWxpbmsoKSkKICAg
ICAgICBwcmludChwYXRoc1stMV0gaWYgcGF0aHMgZWxzZSAnTm8gUjUgbG9ncycpO3JldHVybgog
ICAgaWYgYS5hcHBseSBhbmQgKG5vdCBhLm1vZGUgb3Igbm90IGEuZXhwZWN0ZWRfaXAgb3Igbm90
IGEuaW5zdGFuY2VfaWQgb3Igbm90IGEuY29uZmlybV9jbG91ZF9pbmdyZXNzKTpmYWlsKCdBcHBs
eSByZXF1aXJlcyAtLW1vZGUsIC0tZXhwZWN0ZWQtaXAsIC0taW5zdGFuY2UtaWQgYW5kIC0tY29u
ZmlybS1jbG91ZC1pbmdyZXNzOyBydW4gcmVhZC1vbmx5IHBsYW4gZmlyc3QnKQogICAgaWRlbnQ9
aWRlbnRpdHkoYSk7IGNoZWNrX3NzaCgpCiAgICBsYWJlbD1hLmxhYmVsIG9yIGYne1BST0ZJTEV9
LXtpZGVudFsiaWQiXS5zcGxpdCgiLiIpWy0xXVstMjA6XX0nCiAgICBpZiBub3QgcmUuZnVsbG1h
dGNoKHInW0EtWmEtejAtOV8uLV17MSw0OH0nLGxhYmVsKTpmYWlsKCdJbnZhbGlkIG5vZGUgbGFi
ZWwnKQogICAgZXhpc3Rpbmc9cmVndWxhcihDRkcpIG9yIEJJTi5leGlzdHMoKSBvciBjbWQoJ3N5
c3RlbWN0bCcsJ2NhdCcsU0VSVklDRSxjaGVjaz1GYWxzZSkucmV0dXJuY29kZT09MAogICAgc3Rh
Z2UoJ3BsYW4nKQogICAgcmVjb3JkKCdNT0RFJyxhLm1vZGUgb3IgKCdyZXBhaXIgc3VnZ2VzdGVk
JyBpZiBleGlzdGluZyBlbHNlICdmcmVzaCBzdWdnZXN0ZWQnKSkKICAgIHJlY29yZCgnTEFCRUwn
LGxhYmVsKQogICAgcmVjb3JkKCdQUk9URUNUSU9OJywnTm8gU1NIL25ldHdvcmsvVk5JQy9jbG91
ZCBjaGFuZ2VzOyBPQ0kgZnJlc2ggb25seSBtYXkgYWRkIG9uZSBVRFA0NDMgaG9zdCBydWxlJykK
ICAgIGlmIG5vdCBhLmFwcGx5OgogICAgICAgIGJsb2NrZXJzPVtdCiAgICAgICAgaWYgYS5tb2Rl
PT0nZnJlc2gnIGFuZCBleGlzdGluZyBhbmQgbm90IE1BUktFUi5pc19maWxlKCk6IGJsb2NrZXJz
LmFwcGVuZCgnRXhpc3RpbmcgSFkyOyB1c2UgcmVwYWlyJykKICAgICAgICBpZiBhLm1vZGU9PSdy
ZXBhaXInIGFuZCBub3QgZXhpc3Rpbmc6IGJsb2NrZXJzLmFwcGVuZCgnTm8gSFkyOyB1c2UgZnJl
c2gnKQogICAgICAgIGlmIGV4aXN0aW5nOgogICAgICAgICAgICByZWNvcmQoJ1JFQURfT05MWScs
ZidIWTIgYWN0aXZlPXthY3RpdmUoU0VSVklDRSl9LCBlbmFibGVkPXtlbmFibGVkKFNFUlZJQ0Up
fScpCiAgICAgICAgICAgIHRyeToKICAgICAgICAgICAgICAgIHNlcnZpY2VfZ3JvdXAoKQogICAg
ICAgICAgICAgICAgcmVjb3JkKCdQQVNTJywnS25vd24gdmVyc2lvbiwgc2VydmljZSBpZGVudGl0
eSBhbmQgY29uZmlnIHBhdGgnKQogICAgICAgICAgICAgICAgaWYgcmVndWxhcihDRkcpIGFuZCBj
bWQoJy91c3IvYmluL3B5dGhvbjMnLCctYycsJ2ltcG9ydCB5YW1sJyxjaGVjaz1GYWxzZSkucmV0
dXJuY29kZT09MDoKICAgICAgICAgICAgICAgICAgICBvPWxvYWRfeWFtbChDRkcpOyBuPXJlcGFp
cl9jb25maWcobyk7IHJlY29yZCgnUkVBRF9PTkxZJywnSFkyIHNlY3VyaXR5IHVwZGF0ZSBuZWVk
ZWQ9JytzdHIobyE9bikpCiAgICAgICAgICAgICAgICAgICAgaWYgaWRlbnRbJ3B1YmxpY19pcCdd
OgogICAgICAgICAgICAgICAgICAgICAgICBuYW1lPXRsc19pZGVudGl0eShQYXRoKG9bJ3Rscydd
WydjZXJ0J10pLFBhdGgob1sndGxzJ11bJ2tleSddKSxpZGVudFsncHVibGljX2lwJ10pOyByZWNv
cmQoJ1RMU19TQU4nLG5hbWUpCiAgICAgICAgICAgICAgICBlbHNlOiByZWNvcmQoJ0RFRkVSUkVE
JywnUHlZQU1MIG1pc3Npbmcgb3IgY29uZmlnIGFic2VudDogYXBwbHkgcmVjaGVja3MgYmVmb3Jl
IHdyaXRlcycpCiAgICAgICAgICAgIGV4Y2VwdCBFeGNlcHRpb24gYXMgZXhjOiBibG9ja2Vycy5h
cHBlbmQoc3RyKGV4YykgaWYgdHlwZShleGMpIGlzIFJ1bnRpbWVFcnJvciBlbHNlIHR5cGUoZXhj
KS5fX25hbWVfXykKICAgICAgICB0cnk6IG1vbml0b3JfcHJlZmxpZ2h0KGlkZW50LGxhYmVsKTsg
cmVjb3JkKCdQQVNTJywnTm8gY29uZmxpY3RpbmcgbW9uaXRvciBkZXN0aW5hdGlvbiBmaWxlcycp
CiAgICAgICAgZXhjZXB0IEV4Y2VwdGlvbiBhcyBleGM6IGJsb2NrZXJzLmFwcGVuZChzdHIoZXhj
KSBpZiB0eXBlKGV4YykgaXMgUnVudGltZUVycm9yIGVsc2UgdHlwZShleGMpLl9fbmFtZV9fKQog
ICAgICAgIGZvciBwcm9ibGVtIGluIGJsb2NrZXJzOiByZWNvcmQoJ0JMT0NLRVInLHByb2JsZW0p
CiAgICAgICAgcmVjb3JkKCdQTEFOX09OTFknLCdObyBwYWNrYWdlL2NvbmZpZy9zZXJ2aWNlIHdy
aXRlcy4gQ29weSBleGFjdCBpbnN0YW5jZSBpZCBmcm9tIElERU5USVRZIGZvciBhcHBseS4gQ2xv
dWQgaW5ncmVzcyBhbmQgT0NJIHB1YmxpYyBJUCByZXF1aXJlIGNvbnNvbGUgdmVyaWZpY2F0aW9u
LicpCiAgICAgICAgaWYgYmxvY2tlcnM6IGZhaWwoJ1JlYWQtb25seSBwbGFuIGhhcyBibG9ja2Vy
czsgZG8gbm90IGFwcGx5JykKICAgICAgICByZXR1cm4KICAgIGJhc2U9UGF0aCgnL3Zhci9sb2cv
aHkyLWRlcGxveS9yNScpOyBwcml2YXRlX2RpcihiYXNlKQogICAgIyBPbmUgbG9jayBzaGFyZWQg
YnkgYm90aCBwbGF0Zm9ybSBlbnRyeSBzY3JpcHRzIG9uIHRoZSBzYW1lIG1hY2hpbmUuCiAgICBs
b2NrZGlyPVBhdGgoJy9ydW4vaHkyLXI1Jyk7IHByaXZhdGVfZGlyKGxvY2tkaXIpCiAgICB3aXRo
IChsb2NrZGlyLydpbnN0YWxsLmxvY2snKS5vcGVuKCdhJykgYXMgbG9jazoKICAgICAgICB0cnk6
ZmNudGwuZmxvY2sobG9jayxmY250bC5MT0NLX0VYfGZjbnRsLkxPQ0tfTkIpCiAgICAgICAgZXhj
ZXB0IEJsb2NraW5nSU9FcnJvcjpmYWlsKCdBbm90aGVyIFI1IGluc3RhbGxlciBpcyBhY3RpdmUn
KQogICAgICAgIExPRz1QYXRoKHRlbXBmaWxlLm1rZHRlbXAocHJlZml4PWR0LmRhdGV0aW1lLm5v
dyhkdC50aW1lem9uZS51dGMpLnN0cmZ0aW1lKCclWSVtJWRUJUglTSVTWi0nKSxkaXI9YmFzZSkp
CiAgICAgICAgcmVjb3JkKCdCRUdJTicsZidwcm9maWxlPXtQUk9GSUxFfSBtb2RlPXthLm1vZGV9
IGxhYmVsPXtsYWJlbH0nKQogICAgICAgIHRyeToKICAgICAgICAgICAgc3RhZ2UoJ21vbml0b3Jf
cHJlZmxpZ2h0Jyk7IGZpbGVzPW1vbml0b3JfcHJlZmxpZ2h0KGlkZW50LGxhYmVsKQogICAgICAg
ICAgICBpZiBhLnRva2VuX2ZpbGU6Y2hlY2tfdG9rZW4oUGF0aChhLnRva2VuX2ZpbGUpKQogICAg
ICAgICAgICBpZiBub3QgVE9LRU4uZXhpc3RzKCkgYW5kIG5vdCBhLnRva2VuX2ZpbGU6CiAgICAg
ICAgICAgICAgICAjIEZhaWwgYmVmb3JlIHRvdWNoaW5nIEhZMiB3aGVuIGNyZWRlbnRpYWxzIGNh
bm5vdCBiZSBzdXBwbGllZCBzZWN1cmVseS4KICAgICAgICAgICAgICAgIHRyeToKICAgICAgICAg
ICAgICAgICAgICB3aXRoIG9wZW4oJy9kZXYvdHR5JywndycpIGFzIHR0eToKICAgICAgICAgICAg
ICAgICAgICAgICAgaWYgbm90IG9zLmlzYXR0eSh0dHkuZmlsZW5vKCkpOmZhaWwoJ05vIFRUWSBm
b3IgdG9rZW4gaW5wdXQnKQogICAgICAgICAgICAgICAgZXhjZXB0IE9TRXJyb3I6ZmFpbCgnTm8g
VFRZIGFuZCBubyByb290LW93bmVkIHRva2VuIGZpbGU7IG5vIGNoYW5nZXMnKQogICAgICAgICAg
ICBpZiBNQVJLRVIuZXhpc3RzKCkgb3IgTUFSS0VSLmlzX3N5bWxpbmsoKToKICAgICAgICAgICAg
ICAgIG09anJlYWQoTUFSS0VSKQogICAgICAgICAgICAgICAgaWYgYW55KG0uZ2V0KGspIT12IGZv
ciBrLHYgaW4geydpZCc6aWRlbnRbJ2lkJ10sJ3Byb2ZpbGUnOlBST0ZJTEUsJ2xhYmVsJzpsYWJl
bCwncHVibGljX2lwJzppZGVudFsncHVibGljX2lwJ10sJ2lmYWNlJzppZGVudFsnaWZhY2UnXSwn
Y29uZmlnX3NoYTI1Nic6c2hhKENGRyksJ2NlcnRfc2hhMjU2JzpzaGEoUGF0aCgnL2V0Yy9oeXN0
ZXJpYS9zZXJ2ZXIuY3J0JykpfS5pdGVtcygpKTpmYWlsKCdFeGlzdGluZyBSNSBtYXJrZXIgb3Ig
c2VydmVyIGlkZW50aXR5IGNoYW5nZWQ7IG5vIGF1dG9tYXRpYyByZXN1bWUnKQogICAgICAgICAg
ICAgICAgaWYgbm90IGxpc3RlbmVyX29rKCkgb3Igbm90IGVuYWJsZWQoU0VSVklDRSk6ZmFpbCgn
UHJldmlvdXNseSByZWFkeSBIWTIgdW5oZWFsdGh5OyBubyBibGluZCByZWluc3RhbGwnKQogICAg
ICAgICAgICAgICAgcmVjb3JkKCdSRVNVTUUnLCdSZXRhaW4gSFkyIGNvbmZpZywgY2VydCBhbmQg
cGFzc3dvcmQ7IG1vbml0b3Igc3RhZ2Ugb25seScpCiAgICAgICAgICAgICAgICBpZiBDT01QTEVU
RS5leGlzdHMoKSBvciBDT01QTEVURS5pc19zeW1saW5rKCk6CiAgICAgICAgICAgICAgICAgICAg
Yz1qcmVhZChDT01QTEVURSkKICAgICAgICAgICAgICAgICAgICBpZiBub3QgYWxsKHJlZ3VsYXIo
eCkgZm9yIHggaW4gKE1PTklUT1IsTU9OX1NFUlZJQ0UsTU9OX1RJTUVSLFRPS0VOLFBhdGgoJy9y
b290L2h5Mi1yNS1jbGllbnQtYnVuZGxlLnRhci5neicpKSkgb3IgYy5nZXQoJ2lkJykhPWlkZW50
WydpZCddIG9yIGMuZ2V0KCdjb25maWdfc2hhMjU2JykhPXNoYShDRkcpIG9yIGMuZ2V0KCdtb25p
dG9yX3NoYTI1NicpIT1zaGEoTU9OSVRPUikgb3Igbm90IGFsbChhY3RpdmUoeCkgZm9yIHggaW4g
KCd2bnN0YXQuc2VydmljZScsJ2h5Mi10cmFmZmljLW1vbml0b3IudGltZXInKSkgb3Igbm90IGVu
YWJsZWQoJ2h5Mi10cmFmZmljLW1vbml0b3IudGltZXInKSBvciBub3Qgdm5zdGF0X3NhbXBsZShp
ZGVudFsnaWZhY2UnXSk6ZmFpbCgnQ29tcGxldGVkIFI1IHN0YXRlIHVuaGVhbHRoeSBvciBjaGFu
Z2VkOyBpbnNwZWN0LCBkbyBub3QgcmVjcmVhdGUnKQogICAgICAgICAgICAgICAgICAgIHJlY29y
ZCgnTk9fQ0hBTkdFJywnQWxyZWFkeSBjb21wbGV0ZTsgbm8gZXh0cmEgZW1haWwgb3IgcmVpbnN0
YWxsJyk7andyaXRlKExPRy8ncmVzdWx0Lmpzb24nLHsnc3RhdHVzJzonTk9fQ0hBTkdFJywnZXh0
ZXJuYWxfY2xpZW50JzonTk9UX1RFU1RFRCd9KTsgcmV0dXJuCiAgICAgICAgICAgIGVsc2U6CiAg
ICAgICAgICAgICAgICBpZiBhLm1vZGU9PSdmcmVzaCcgYW5kIGV4aXN0aW5nOmZhaWwoJ0V4aXN0
aW5nIEhZMiBkZXRlY3RlZDsgdXNlIGV4cGxpY2l0IHJlcGFpciwgbm90IGZyZXNoJykKICAgICAg
ICAgICAgICAgIGlmIGEubW9kZT09J3JlcGFpcicgYW5kIG5vdCBleGlzdGluZzpmYWlsKCdObyBl
eGlzdGluZyBIWTI7IHVzZSBleHBsaWNpdCBmcmVzaCcpCiAgICAgICAgICAgICAgICAjIE9ubHkg
aW5zdGFsbCBQeVlBTUwgaWYgYWJzZW50LCBhbmQgbmV2ZXIgdXBkYXRlIGEgcnVubmluZyBIWTIg
YmluYXJ5LgogICAgICAgICAgICAgICAgaWYgY21kKCcvdXNyL2Jpbi9weXRob24zJywnLWMnLCdp
bXBvcnQgeWFtbCcsY2hlY2s9RmFsc2UpLnJldHVybmNvZGU6YXB0KCdweXRob24zLXlhbWwnKQog
ICAgICAgICAgICAgICAgaWYgYS5tb2RlPT0nZnJlc2gnOmZyZXNoKGlkZW50LGxhYmVsKQogICAg
ICAgICAgICAgICAgZWxzZTpwcmVwYXJlX2V4aXN0aW5nKGlkZW50LGxhYmVsKQogICAgICAgICAg
ICAgICAgaWYgbm90IGxpc3RlbmVyX29rKCkgb3Igbm90IGVuYWJsZWQoU0VSVklDRSk6ZmFpbCgn
SFkyIGdhdGUgaW5jb21wbGV0ZSAoYWN0aXZlIGxpc3RlbmVyICsgZW5hYmxlZCByZXF1aXJlZCkn
KQogICAgICAgICAgICAgICAgandyaXRlKE1BUktFUix7J2lkJzppZGVudFsnaWQnXSwncHJvZmls
ZSc6UFJPRklMRSwnbGFiZWwnOmxhYmVsLCdwdWJsaWNfaXAnOmlkZW50WydwdWJsaWNfaXAnXSwn
aWZhY2UnOmlkZW50WydpZmFjZSddLCdjb25maWdfc2hhMjU2JzpzaGEoQ0ZHKSwnY2VydF9zaGEy
NTYnOnNoYShQYXRoKCcvZXRjL2h5c3RlcmlhL3NlcnZlci5jcnQnKSl9KQogICAgICAgICAgICAg
ICAgcmVjb3JkKCdQQVNTJywnSFkyIHJlYWR5IG1hcmtlciBzYXZlZCBiZWZvcmUgbW9uaXRvciBz
dGFnZScpCiAgICAgICAgICAgIG1vbml0b3JfaW5zdGFsbChhLGlkZW50LGxhYmVsLGZpbGVzKQog
ICAgICAgICAgICBqd3JpdGUoTE9HLydyZXN1bHQuanNvbicseydzdGF0dXMnOidTRVJWRVJfTU9O
SVRPUl9SRUFEWScsJ2dtYWlsX2RlbGl2ZXJ5JzonTk9UX1ZFUklGSUVEJywnZXh0ZXJuYWxfY2xp
ZW50JzonTk9UX1RFU1RFRCcsJ3RpbWVyX25hdHVyYWxfZmlyZSc6J05PVF9URVNURUQnLCdyZWJv
b3QnOidOT1RfVEVTVEVEJ30pCiAgICAgICAgICAgIHJlY29yZCgnU0VSVkVSX01PTklUT1JfUkVB
RFknLCdDb25maXJtIEdtYWlsLCBleHRlcm5hbCBjbGllbnQsIG5hdHVyYWwgdGltZXIgZmlyZSBz
ZXBhcmF0ZWx5OyBubyBhdXRvbWF0aWMgcmVib290JykKICAgICAgICBleGNlcHQgQmFzZUV4Y2Vw
dGlvbiBhcyBleGM6CiAgICAgICAgICAgICMgWUFNTCBleGNlcHRpb25zIG1heSBpbmNsdWRlIHNl
Y3JldHMgaW4gc291cmNlIHNuaXBwZXRzLiBEbyBub3QgcGVyc2lzdCB0aGVpciB0ZXh0LgogICAg
ICAgICAgICBtc2c9c3RyKGV4YykgaWYgdHlwZShleGMpIGlzIFJ1bnRpbWVFcnJvciBlbHNlIHR5
cGUoZXhjKS5fX25hbWVfXwogICAgICAgICAgICByZWNvcmQoJ0ZBSUxFRCcsbXNnKQogICAgICAg
ICAgICBqd3JpdGUoTE9HLydyZXN1bHQuanNvbicseydzdGF0dXMnOidGQUlMRUQnLCdzdGFnZSc6
U1RBR0UsJ3JlYXNvbic6bXNnLCdoeTJfbWFya2VyX3ByZXNlbnQnOk1BUktFUi5pc19maWxlKCl9
KQogICAgICAgICAgICByYWlzZQogICAgICAgIGZpbmFsbHk6cHJpbnQoJ1J1biBsb2c6JyxMT0cs
Zmx1c2g9VHJ1ZSkKCmlmIF9fbmFtZV9fPT0nX19tYWluX18nOgogICAgb3MudW1hc2soMG8wNzcp
CiAgICBvcy5lbnZpcm9uWydERUJJQU5fRlJPTlRFTkQnXT0nbm9uaW50ZXJhY3RpdmUnCiAgICBv
cy5lbnZpcm9uWydORUVEUkVTVEFSVF9NT0RFJ109J2wnCiAgICBkZWYgaW50ZXJydXB0ZWQoc2ln
bnVtLGZyYW1lKTogcmFpc2UgUnVudGltZUVycm9yKCdJbnRlcnJ1cHRlZCBieSBzaWduYWwgJytz
dHIoc2lnbnVtKSkKICAgIGZvciBzaWcgaW4gKHNpZ25hbC5TSUdIVVAsc2lnbmFsLlNJR1RFUk0p
OiBzaWduYWwuc2lnbmFsKHNpZyxpbnRlcnJ1cHRlZCkKICAgIHRyeTogbWFpbigpCiAgICBleGNl
cHQgKEV4Y2VwdGlvbixLZXlib2FyZEludGVycnVwdCkgYXMgZXhjOgogICAgICAgIHByaW50KCdT
VE9QOicsc3RyKGV4YykgaWYgdHlwZShleGMpIGlzIFJ1bnRpbWVFcnJvciBlbHNlIHR5cGUoZXhj
KS5fX25hbWVfXyxmaWxlPXN5cy5zdGRlcnIpO3N5cy5leGl0KDEpCgpQWV9SNV9JTlNUQUxMRVIK
# PAYLOAD_R5_END
# PAYLOAD_ADDON_START
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIEhZMiBSNSBwb3N0LWluc3RhbGwgYWRkLW9uOiBBUFQgY2Fj
aGUgY2xlYW51cCArIHJvb3QgZmlsZXN5c3RlbSBhbGVydHMKIyBSZXF1aXJlcyBzdWNjZXNzZnVs
IEdDUCBIWTIgUjUgZnJlc2ggaW5zdGFsbGF0aW9uLgpzZXQgLUVldW8gcGlwZWZhaWwKdW1hc2sg
MDc3CgpkaWUoKSB7IHByaW50ZiAnU1RPUDogJXNcbicgIiQqIiA+JjI7IGV4aXQgMTsgfQpbWyAi
JHtFVUlEfSIgLWVxIDAgXV0gfHwgZGllICJSdW4gd2l0aCBzdWRvL3Jvb3QuIgpjb21tYW5kIC12
IHB5dGhvbjMgPi9kZXYvbnVsbCAyPiYxIHx8IGRpZSAicHl0aG9uMyBpcyByZXF1aXJlZC4iCmNv
bW1hbmQgLXYgc3lzdGVtY3RsID4vZGV2L251bGwgMj4mMSB8fCBkaWUgInN5c3RlbWQgaXMgcmVx
dWlyZWQuIgoKcHl0aG9uMyAtIDw8J1BZJwppbXBvcnQgYXN0LCBqc29uLCBvcywgc3RhdCwgc3Vi
cHJvY2Vzcywgc3lzCmZyb20gcGF0aGxpYiBpbXBvcnQgUGF0aAoKbWFya2VyID0gUGF0aCgiL2V0
Yy9oeXN0ZXJpYS8uaHkyLXI1LXJlYWR5Lmpzb24iKQpjb21wbGV0ZSA9IFBhdGgoIi9ldGMvaHlz
dGVyaWEvLmh5Mi1yNS1tb25pdG9yLmpzb24iKQptb25pdG9yID0gUGF0aCgiL3Vzci9sb2NhbC9z
YmluL2h5Mi10cmFmZmljLXJlcG9ydC5weSIpCnRva2VuID0gUGF0aCgiL2V0Yy9oeTItdHJhZmZp
Yy1tb25pdG9yL2Nsb3VkZmxhcmVfYXBpX3Rva2VuIikKCmZvciBwIGluIChtYXJrZXIsIGNvbXBs
ZXRlLCBtb25pdG9yLCB0b2tlbik6CiAgICBpZiBwLmlzX3N5bWxpbmsoKSBvciBub3QgcC5pc19m
aWxlKCk6CiAgICAgICAgcmFpc2UgU3lzdGVtRXhpdChmIlNUT1A6IHJlcXVpcmVkIFI1IGZpbGUg
bWlzc2luZyBvciB1bnNhZmU6IHtwfSIpCgpmb3IgcCBpbiAobWFya2VyLCBjb21wbGV0ZSk6CiAg
ICBzdCA9IHAuc3RhdCgpCiAgICBpZiBzdC5zdF91aWQgIT0gMCBvciBzdGF0LlNfSU1PREUoc3Qu
c3RfbW9kZSkgJiAwbzA3NzoKICAgICAgICByYWlzZSBTeXN0ZW1FeGl0KGYiU1RPUDogdW5zYWZl
IHBlcm1pc3Npb25zIG9uIHtwfSIpCgptID0ganNvbi5sb2FkcyhtYXJrZXIucmVhZF90ZXh0KCkp
CmMgPSBqc29uLmxvYWRzKGNvbXBsZXRlLnJlYWRfdGV4dCgpKQppZiBtLmdldCgicHJvZmlsZSIp
ICE9ICJnY3AiIG9yIGMuZ2V0KCJwcm9maWxlIikgIT0gImdjcCIgb3IgbS5nZXQoImlkIikgIT0g
Yy5nZXQoImlkIik6CiAgICByYWlzZSBTeXN0ZW1FeGl0KCJTVE9QOiBSNSBHQ1AgbWFya2VyIG1p
c21hdGNoIikKaWYgbm90IG0uZ2V0KCJpZCIpIG9yIG5vdCBtLmdldCgicHVibGljX2lwIikgb3Ig
bm90IG0uZ2V0KCJpZmFjZSIpOgogICAgcmFpc2UgU3lzdGVtRXhpdCgiU1RPUDogaW5jb21wbGV0
ZSBSNSBpZGVudGl0eSBtYXJrZXIiKQoKc3QgPSB0b2tlbi5zdGF0KCkKaWYgc3Quc3RfdWlkICE9
IDAgb3Igc3RhdC5TX0lNT0RFKHN0LnN0X21vZGUpICE9IDBvNjAwIG9yIG5vdCB0b2tlbi5yZWFk
X3RleHQoKS5zdHJpcCgpOgogICAgcmFpc2UgU3lzdGVtRXhpdCgiU1RPUDogQ2xvdWRmbGFyZSB0
b2tlbiBtdXN0IGJlIHJvb3Qtb3duZWQgbW9kZSAwNjAwIikKCnNvdXJjZSA9IG1vbml0b3IucmVh
ZF90ZXh0KCkKaWYgIlJvdGF0aW5nRmlsZUhhbmRsZXIiIG5vdCBpbiBzb3VyY2Ugb3IgIm1heEJ5
dGVzPTEwNDg1NzYiIG5vdCBpbiBzb3VyY2Ugb3IgImJhY2t1cENvdW50PTQiIG5vdCBpbiBzb3Vy
Y2U6CiAgICByYWlzZSBTeXN0ZW1FeGl0KCJTVE9QOiBleHBlY3RlZCBSNSAxTUIvNC1iYWNrdXAg
bW9uaXRvciBsb2cgcm90YXRpb24gbm90IGZvdW5kIikKCnRyZWUgPSBhc3QucGFyc2Uoc291cmNl
KQp2YWx1ZXMgPSB7fQpmb3Igbm9kZSBpbiB0cmVlLmJvZHk6CiAgICBpZiBpc2luc3RhbmNlKG5v
ZGUsIGFzdC5Bc3NpZ24pOgogICAgICAgIGZvciB0YXJnZXQgaW4gbm9kZS50YXJnZXRzOgogICAg
ICAgICAgICBpZiBpc2luc3RhbmNlKHRhcmdldCwgYXN0Lk5hbWUpIGFuZCB0YXJnZXQuaWQgaW4g
eyJBQ0NPVU5UX0lEIiwgIlNFTkRFUiIsICJSRUNJUElFTlQifToKICAgICAgICAgICAgICAgIHZh
bHVlc1t0YXJnZXQuaWRdID0gYXN0LmxpdGVyYWxfZXZhbChub2RlLnZhbHVlKQppZiBzZXQodmFs
dWVzKSAhPSB7IkFDQ09VTlRfSUQiLCAiU0VOREVSIiwgIlJFQ0lQSUVOVCJ9OgogICAgcmFpc2Ug
U3lzdGVtRXhpdCgiU1RPUDogY2Fubm90IHJlYWQgQ2xvdWRmbGFyZSBtYWlsIHNldHRpbmdzIGZy
b20gdGhlIGluc3RhbGxlZCBSNSBtb25pdG9yIikKaWYgbm90IGFsbChpc2luc3RhbmNlKHZhbHVl
c1trXSwgc3RyKSBhbmQgdmFsdWVzW2tdIGZvciBrIGluIHZhbHVlcyk6CiAgICByYWlzZSBTeXN0
ZW1FeGl0KCJTVE9QOiBpbnZhbGlkIENsb3VkZmxhcmUgbWFpbCBzZXR0aW5ncyIpCgpmb3Igc2Vy
dmljZSBpbiAoImh5c3RlcmlhLXNlcnZlci5zZXJ2aWNlIiwgInZuc3RhdC5zZXJ2aWNlIiwgImh5
Mi10cmFmZmljLW1vbml0b3IudGltZXIiKToKICAgIHIgPSBzdWJwcm9jZXNzLnJ1bihbInN5c3Rl
bWN0bCIsICJpcy1hY3RpdmUiLCAiLS1xdWlldCIsIHNlcnZpY2VdKQogICAgaWYgci5yZXR1cm5j
b2RlOgogICAgICAgIHJhaXNlIFN5c3RlbUV4aXQoZiJTVE9QOiByZXF1aXJlZCBzZXJ2aWNlIGlz
IG5vdCBhY3RpdmU6IHtzZXJ2aWNlfSIpCmZvciBzZXJ2aWNlIGluICgiaHlzdGVyaWEtc2VydmVy
LnNlcnZpY2UiLCAidm5zdGF0LnNlcnZpY2UiLCAiaHkyLXRyYWZmaWMtbW9uaXRvci50aW1lciIp
OgogICAgciA9IHN1YnByb2Nlc3MucnVuKFsic3lzdGVtY3RsIiwgImlzLWVuYWJsZWQiLCAiLS1x
dWlldCIsIHNlcnZpY2VdKQogICAgaWYgci5yZXR1cm5jb2RlOgogICAgICAgIHJhaXNlIFN5c3Rl
bUV4aXQoZiJTVE9QOiByZXF1aXJlZCBzZXJ2aWNlIGlzIG5vdCBlbmFibGVkOiB7c2VydmljZX0i
KQoKcHJpbnQoIlBSRUZMSUdIVCBQQVNTIikKcHJpbnQoIlI1IGluc3RhbmNlIElEOiIsIG1bImlk
Il0pCnByaW50KCJSNSBwdWJsaWMgSVA6IiwgbVsicHVibGljX2lwIl0pCnByaW50KCJSNSBpbnRl
cmZhY2U6IiwgbVsiaWZhY2UiXSkKcHJpbnQoIlI1IG1vbml0b3IgbG9nIHJvdGF0aW9uOiAxTUIs
IDQgYmFja3VwcyIpCnByaW50KCJDbG91ZGZsYXJlIG1haWwgc2V0dGluZ3M6IHJlYWQgZnJvbSBp
bnN0YWxsZWQgUjUgbW9uaXRvciAodG9rZW4gbm90IGRpc3BsYXllZCkiKQpQWQoKVE1QPSIkKG1r
dGVtcCAtZCkiCnRyYXAgJ3JtIC1yZiAiJFRNUCInIEVYSVQKCmNhdCA+IiRUTVAvYXB0LWNhY2hl
LWNsZWFuLnNoIiA8PCdFT0YnCiMhL2Jpbi9zaApzZXQgLWV1Ci91c3IvYmluL2FwdC1nZXQgY2xl
YW4KL3Vzci9iaW4vYXB0LWdldCBhdXRvY2xlYW4gLXkKRU9GCmNobW9kIDA3NTUgIiRUTVAvYXB0
LWNhY2hlLWNsZWFuLnNoIgoKY2F0ID4iJFRNUC9hcHQtY2FjaGUtY2xlYW4uc2VydmljZSIgPDwn
RU9GJwpbVW5pdF0KRGVzY3JpcHRpb249Q2xlYW4gQVBUIHBhY2thZ2UgY2FjaGUgd2l0aG91dCBy
ZW1vdmluZyBpbnN0YWxsZWQgcGFja2FnZXMKQWZ0ZXI9bG9jYWwtZnMudGFyZ2V0CgpbU2Vydmlj
ZV0KVHlwZT1vbmVzaG90ClVzZXI9cm9vdApHcm91cD1yb290ClVNYXNrPTAwNzcKRXhlY1N0YXJ0
PS91c3IvbG9jYWwvc2Jpbi9hcHQtY2FjaGUtY2xlYW4uc2gKTmljZT0xMApJT1NjaGVkdWxpbmdD
bGFzcz1pZGxlCkVPRgoKY2F0ID4iJFRNUC9hcHQtY2FjaGUtY2xlYW4udGltZXIiIDw8J0VPRicK
W1VuaXRdCkRlc2NyaXB0aW9uPVdlZWtseSBBUFQgY2FjaGUgY2xlYW51cAoKW1RpbWVyXQpPbkNh
bGVuZGFyPVN1biAqLSotKiAwNDozMDowMCBVVEMKUGVyc2lzdGVudD10cnVlCkFjY3VyYWN5U2Vj
PTVtaW4KVW5pdD1hcHQtY2FjaGUtY2xlYW4uc2VydmljZQoKW0luc3RhbGxdCldhbnRlZEJ5PXRp
bWVycy50YXJnZXQKRU9GCgpjYXQgPiIkVE1QL2h5Mi1kaXNrLWFsZXJ0LnB5IiA8PCdQWUVPRicK
IyEvdXNyL2Jpbi9weXRob24zCmltcG9ydCBhcmdwYXJzZQppbXBvcnQgYXN0CmltcG9ydCBqc29u
CmltcG9ydCBvcwppbXBvcnQgc2h1dGlsCmltcG9ydCBzdGF0CmltcG9ydCB0ZW1wZmlsZQppbXBv
cnQgdXJsbGliLmVycm9yCmltcG9ydCB1cmxsaWIucmVxdWVzdApmcm9tIGRhdGV0aW1lIGltcG9y
dCBkYXRldGltZSwgdGltZXpvbmUKZnJvbSBwYXRobGliIGltcG9ydCBQYXRoCgpNT05JVE9SID0g
UGF0aCgiL3Vzci9sb2NhbC9zYmluL2h5Mi10cmFmZmljLXJlcG9ydC5weSIpClRPS0VOX0ZJTEUg
PSBQYXRoKCIvZXRjL2h5Mi10cmFmZmljLW1vbml0b3IvY2xvdWRmbGFyZV9hcGlfdG9rZW4iKQpT
VEFURV9ESVIgPSBQYXRoKCIvdmFyL2xpYi9oeTItZGlzay1hbGVydCIpClNUQVRFX0ZJTEUgPSBT
VEFURV9ESVIgLyAic3RhdGUuanNvbiIKV0FSTl9QQ1QgPSA4MC4wCkNSSVRJQ0FMX1BDVCA9IDkw
LjAKUkVDT1ZFUllfUENUID0gNzUuMAoKCmRlZiBtYWlsX3NldHRpbmdzKCk6CiAgICB0cmVlID0g
YXN0LnBhcnNlKE1PTklUT1IucmVhZF90ZXh0KGVuY29kaW5nPSJ1dGYtOCIpKQogICAgdmFsdWVz
ID0ge30KICAgIGZvciBub2RlIGluIHRyZWUuYm9keToKICAgICAgICBpZiBpc2luc3RhbmNlKG5v
ZGUsIGFzdC5Bc3NpZ24pOgogICAgICAgICAgICBmb3IgdGFyZ2V0IGluIG5vZGUudGFyZ2V0czoK
ICAgICAgICAgICAgICAgIGlmIGlzaW5zdGFuY2UodGFyZ2V0LCBhc3QuTmFtZSkgYW5kIHRhcmdl
dC5pZCBpbiB7IkFDQ09VTlRfSUQiLCAiU0VOREVSIiwgIlJFQ0lQSUVOVCJ9OgogICAgICAgICAg
ICAgICAgICAgIHZhbHVlc1t0YXJnZXQuaWRdID0gYXN0LmxpdGVyYWxfZXZhbChub2RlLnZhbHVl
KQogICAgaWYgc2V0KHZhbHVlcykgIT0geyJBQ0NPVU5UX0lEIiwgIlNFTkRFUiIsICJSRUNJUElF
TlQifToKICAgICAgICByYWlzZSBSdW50aW1lRXJyb3IoIkNhbm5vdCByZWFkIG1haWwgc2V0dGlu
Z3MgZnJvbSBSNSBtb25pdG9yIikKICAgIHJldHVybiB2YWx1ZXMKCgpkZWYgcmVhZF90b2tlbigp
OgogICAgaWYgVE9LRU5fRklMRS5pc19zeW1saW5rKCk6CiAgICAgICAgcmFpc2UgUnVudGltZUVy
cm9yKCJUb2tlbiBwYXRoIGlzIGEgc3ltbGluayIpCiAgICBzdCA9IFRPS0VOX0ZJTEUuc3RhdCgp
CiAgICBpZiBzdC5zdF91aWQgIT0gMCBvciBzdGF0LlNfSU1PREUoc3Quc3RfbW9kZSkgIT0gMG82
MDA6CiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKCJUb2tlbiBtdXN0IGJlIHJvb3Qtb3duZWQg
bW9kZSAwNjAwIikKICAgIHZhbHVlID0gVE9LRU5fRklMRS5yZWFkX3RleHQoZW5jb2Rpbmc9InV0
Zi04Iikuc3RyaXAoKQogICAgaWYgbm90IHZhbHVlIG9yIGFueShjaC5pc3NwYWNlKCkgZm9yIGNo
IGluIHZhbHVlKToKICAgICAgICByYWlzZSBSdW50aW1lRXJyb3IoIlRva2VuIGlzIGVtcHR5IG9y
IGludmFsaWQiKQogICAgcmV0dXJuIHZhbHVlCgoKZGVmIHNlbmRfZW1haWwoc3ViamVjdCwgYm9k
eSk6CiAgICBjZmcgPSBtYWlsX3NldHRpbmdzKCkKICAgIHBheWxvYWQgPSB7CiAgICAgICAgImZy
b20iOiBjZmdbIlNFTkRFUiJdLAogICAgICAgICJ0byI6IGNmZ1siUkVDSVBJRU5UIl0sCiAgICAg
ICAgInN1YmplY3QiOiBzdWJqZWN0LAogICAgICAgICJ0ZXh0IjogYm9keSwKICAgIH0KICAgIHJl
cSA9IHVybGxpYi5yZXF1ZXN0LlJlcXVlc3QoCiAgICAgICAgZiJodHRwczovL2FwaS5jbG91ZGZs
YXJlLmNvbS9jbGllbnQvdjQvYWNjb3VudHMve2NmZ1snQUNDT1VOVF9JRCddfS9lbWFpbC9zZW5k
aW5nL3NlbmQiLAogICAgICAgIGRhdGE9anNvbi5kdW1wcyhwYXlsb2FkLCBlbnN1cmVfYXNjaWk9
RmFsc2UpLmVuY29kZSgidXRmLTgiKSwKICAgICAgICBoZWFkZXJzPXsKICAgICAgICAgICAgIkF1
dGhvcml6YXRpb24iOiBmIkJlYXJlciB7cmVhZF90b2tlbigpfSIsCiAgICAgICAgICAgICJDb250
ZW50LVR5cGUiOiAiYXBwbGljYXRpb24vanNvbiIsCiAgICAgICAgfSwKICAgICAgICBtZXRob2Q9
IlBPU1QiLAogICAgKQogICAgdHJ5OgogICAgICAgIHdpdGggdXJsbGliLnJlcXVlc3QudXJsb3Bl
bihyZXEsIHRpbWVvdXQ9MzApIGFzIHJlc3BvbnNlOgogICAgICAgICAgICByZXN1bHQgPSBqc29u
LmxvYWRzKHJlc3BvbnNlLnJlYWQoKS5kZWNvZGUoInV0Zi04IiwgZXJyb3JzPSJyZXBsYWNlIikp
CiAgICBleGNlcHQgdXJsbGliLmVycm9yLkhUVFBFcnJvciBhcyBleGM6CiAgICAgICAgcmFpc2Ug
UnVudGltZUVycm9yKGYiQ2xvdWRmbGFyZSBIVFRQIHtleGMuY29kZX0iKSBmcm9tIE5vbmUKICAg
IGV4Y2VwdCB1cmxsaWIuZXJyb3IuVVJMRXJyb3I6CiAgICAgICAgcmFpc2UgUnVudGltZUVycm9y
KCJDbG91ZGZsYXJlIG5ldHdvcmsvc2VuZCBlcnJvcjsgcmVzdWx0IG1heSBiZSB1bmtub3duIikg
ZnJvbSBOb25lCgogICAgaWYgcmVzdWx0LmdldCgic3VjY2VzcyIpIGlzIG5vdCBUcnVlOgogICAg
ICAgIGNvZGVzID0gW3guZ2V0KCJjb2RlIikgZm9yIHggaW4gcmVzdWx0LmdldCgiZXJyb3JzIiwg
W10pIGlmIGlzaW5zdGFuY2UoeCwgZGljdCldCiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKGYi
Q2xvdWRmbGFyZSBBUEkgcmVqZWN0ZWQgZW1haWw7IGVycm9yIGNvZGVzPXtjb2Rlc30iKQogICAg
aW5mbyA9IHJlc3VsdC5nZXQoInJlc3VsdCIpIG9yIHt9CiAgICBhY2NlcHRlZCA9IHNldChpbmZv
LmdldCgiZGVsaXZlcmVkIikgb3IgW10pIHwgc2V0KGluZm8uZ2V0KCJxdWV1ZWQiKSBvciBbXSkK
ICAgIGlmIGNmZ1siUkVDSVBJRU5UIl0gbm90IGluIGFjY2VwdGVkOgogICAgICAgIHJhaXNlIFJ1
bnRpbWVFcnJvcigiQ2xvdWRmbGFyZSBBUEkgZGlkIG5vdCBjb25maXJtIHJlY2lwaWVudCBhcyBk
ZWxpdmVyZWQvcXVldWVkIikKICAgIHByaW50KCJFTUFJTF9BUElfQUNDRVBURUQgbWVzc2FnZV9p
ZD0iICsgc3RyKGluZm8uZ2V0KCJtZXNzYWdlX2lkIiwgInVua25vd24iKSkpCgoKZGVmIGRpc2tf
aW5mbygpOgogICAgdXNhZ2UgPSBzaHV0aWwuZGlza191c2FnZSgiLyIpCiAgICBwY3QgPSAxMDAu
MCAqIHVzYWdlLnVzZWQgLyAodXNhZ2UudXNlZCArIHVzYWdlLmZyZWUpCiAgICByZXR1cm4gdXNh
Z2UsIHBjdAoKCmRlZiBsb2FkX3N0YXRlKCk6CiAgICBTVEFURV9ESVIubWtkaXIobW9kZT0wbzcw
MCwgcGFyZW50cz1UcnVlLCBleGlzdF9vaz1UcnVlKQogICAgc3QgPSBTVEFURV9ESVIuc3RhdCgp
CiAgICBpZiBzdC5zdF91aWQgIT0gMCBvciBzdGF0LlNfSU1PREUoc3Quc3RfbW9kZSkgIT0gMG83
MDA6CiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKCJVbnNhZmUgZGlzayBhbGVydCBzdGF0ZSBk
aXJlY3RvcnkiKQogICAgaWYgU1RBVEVfRklMRS5pc19zeW1saW5rKCk6CiAgICAgICAgcmFpc2Ug
UnVudGltZUVycm9yKCJEaXNrIGFsZXJ0IHN0YXRlIGZpbGUgaXMgYSBzeW1saW5rIikKICAgIGlm
IG5vdCBTVEFURV9GSUxFLmV4aXN0cygpOgogICAgICAgIHJldHVybiB7InNjaGVtYSI6IDEsICJs
ZXZlbCI6IDAsICJ1cGRhdGVkX3V0YyI6IE5vbmV9CiAgICBzdCA9IFNUQVRFX0ZJTEUuc3RhdCgp
CiAgICBpZiBzdC5zdF91aWQgIT0gMCBvciBzdGF0LlNfSU1PREUoc3Quc3RfbW9kZSkgIT0gMG82
MDA6CiAgICAgICAgcmFpc2UgUnVudGltZUVycm9yKCJVbnNhZmUgZGlzayBhbGVydCBzdGF0ZSBm
aWxlIikKICAgIHN0YXRlID0ganNvbi5sb2FkcyhTVEFURV9GSUxFLnJlYWRfdGV4dChlbmNvZGlu
Zz0idXRmLTgiKSkKICAgIGlmIHN0YXRlLmdldCgic2NoZW1hIikgIT0gMSBvciBzdGF0ZS5nZXQo
ImxldmVsIikgbm90IGluICgwLCAxLCAyKToKICAgICAgICByYWlzZSBSdW50aW1lRXJyb3IoIlVu
a25vd24gZGlzayBhbGVydCBzdGF0ZSBzY2hlbWEiKQogICAgcmV0dXJuIHN0YXRlCgoKZGVmIHNh
dmVfc3RhdGUoc3RhdGUpOgogICAgZmQsIG5hbWUgPSB0ZW1wZmlsZS5ta3N0ZW1wKHByZWZpeD0i
LnN0YXRlLSIsIGRpcj1TVEFURV9ESVIpCiAgICB0cnk6CiAgICAgICAgd2l0aCBvcy5mZG9wZW4o
ZmQsICJ3IiwgZW5jb2Rpbmc9InV0Zi04IikgYXMgZjoKICAgICAgICAgICAganNvbi5kdW1wKHN0
YXRlLCBmLCBlbnN1cmVfYXNjaWk9RmFsc2UsIGluZGVudD0yKQogICAgICAgICAgICBmLndyaXRl
KCJcbiIpCiAgICAgICAgICAgIGYuZmx1c2goKQogICAgICAgICAgICBvcy5mc3luYyhmLmZpbGVu
bygpKQogICAgICAgIG9zLmNobW9kKG5hbWUsIDBvNjAwKQogICAgICAgIG9zLnJlcGxhY2UobmFt
ZSwgU1RBVEVfRklMRSkKICAgICAgICBkZmQgPSBvcy5vcGVuKFNUQVRFX0RJUiwgb3MuT19ESVJF
Q1RPUlkpCiAgICAgICAgdHJ5OgogICAgICAgICAgICBvcy5mc3luYyhkZmQpCiAgICAgICAgZmlu
YWxseToKICAgICAgICAgICAgb3MuY2xvc2UoZGZkKQogICAgZmluYWxseToKICAgICAgICBpZiBv
cy5wYXRoLmV4aXN0cyhuYW1lKToKICAgICAgICAgICAgb3MudW5saW5rKG5hbWUpCgoKZGVmIGZv
cm1hdF9ib2R5KHRpdGxlLCB1c2FnZSwgcGN0LCBsZXZlbCk6CiAgICB0b3RhbCA9IHVzYWdlLnRv
dGFsIC8gKDEwMjQgKiogMykKICAgIHVzZWQgPSB1c2FnZS51c2VkIC8gKDEwMjQgKiogMykKICAg
IGZyZWUgPSB1c2FnZS5mcmVlIC8gKDEwMjQgKiogMykKICAgIHJldHVybiAiXG4iLmpvaW4oWwog
ICAgICAgIHRpdGxlLAogICAgICAgICLlrp7kvovvvJoiICsgb3MudW5hbWUoKS5ub2RlbmFtZSwK
ICAgICAgICAi5qC55YiG5Yy677yaLyIsCiAgICAgICAgZiLkvb/nlKjnjofvvJp7cGN0Oi4xZn0l
IiwKICAgICAgICBmIuaAu+WuuemHj++8mnt0b3RhbDouMmZ9IEdpQiIsCiAgICAgICAgZiLlt7Lk
vb/nlKjvvJp7dXNlZDouMmZ9IEdpQiIsCiAgICAgICAgZiLlj6/nlKjvvJp7ZnJlZTouMmZ9IEdp
QiIsCiAgICAgICAgZiLlkYrorabnirbmgIHvvJp7bGV2ZWx9IiwKICAgICAgICAi6aKE6K2m6ZiI
5YC877yaODAl77yb5Lil6YeN6ZiI5YC877yaOTAl77yb5oGi5aSN6ZiI5YC877yaNzUl44CCIiwK
ICAgICAgICAi5qOA5p+l5pe26Ze0IFVUQ++8miIgKyBkYXRldGltZS5ub3codGltZXpvbmUudXRj
KS5pc29mb3JtYXQoKSwKICAgIF0pCgoKZGVmIG1haW4oKToKICAgIGlmIG9zLmdldGV1aWQoKSAh
PSAwOgogICAgICAgIHJhaXNlIFJ1bnRpbWVFcnJvcigiTXVzdCBydW4gYXMgcm9vdCIpCiAgICBw
YXJzZXIgPSBhcmdwYXJzZS5Bcmd1bWVudFBhcnNlcigpCiAgICBwYXJzZXIuYWRkX2FyZ3VtZW50
KCItLXRlc3QtZW1haWwiLCBhY3Rpb249InN0b3JlX3RydWUiKQogICAgYXJncyA9IHBhcnNlci5w
YXJzZV9hcmdzKCkKCiAgICB1c2FnZSwgcGN0ID0gZGlza19pbmZvKCkKICAgIHN0YXRlID0gbG9h
ZF9zdGF0ZSgpCiAgICBvbGQgPSBpbnQoc3RhdGVbImxldmVsIl0pCgogICAgaWYgYXJncy50ZXN0
X2VtYWlsOgogICAgICAgIHNlbmRfZW1haWwoCiAgICAgICAgICAgICJWUFPmtYHph4/miqXlkYrv
vZzno4Hnm5jnm5Hmjqfpk77ot6/mtYvor5XvvZwiICsgb3MudW5hbWUoKS5ub2RlbmFtZSwKICAg
ICAgICAgICAgZm9ybWF0X2JvZHkoIuejgeebmOebkeaOp+mCruS7tumTvui3r+a1i+ivle+8m+i/
meS4jeaYr+ejgeebmOWRiuitpuOAgiIsIHVzYWdlLCBwY3QsICJURVNUIiksCiAgICAgICAgKQog
ICAgICAgIHJldHVybgoKICAgIGlmIHBjdCA8PSBSRUNPVkVSWV9QQ1Q6CiAgICAgICAgbmV3ID0g
MAogICAgZWxpZiBwY3QgPj0gQ1JJVElDQUxfUENUOgogICAgICAgIG5ldyA9IDIKICAgIGVsaWYg
cGN0ID49IFdBUk5fUENUOgogICAgICAgIG5ldyA9IG1heChvbGQsIDEpCiAgICBlbHNlOgogICAg
ICAgIG5ldyA9IG9sZAoKICAgIGlmIG5ldyA+IG9sZDoKICAgICAgICBsZXZlbF9uYW1lID0gIuS4
pemHjeWRiuitpiIgaWYgbmV3ID09IDIgZWxzZSAi6aKE6K2mIgogICAgICAgIHNlbmRfZW1haWwo
CiAgICAgICAgICAgIGYiVlBT5rWB6YeP5oql5ZGK772c56OB55uYe2xldmVsX25hbWV9772ce3Bj
dDouMWZ9Je+9nHtvcy51bmFtZSgpLm5vZGVuYW1lfSIsCiAgICAgICAgICAgIGZvcm1hdF9ib2R5
KCLmoLnliIbljLrno4Hnm5giICsgbGV2ZWxfbmFtZSwgdXNhZ2UsIHBjdCwgbGV2ZWxfbmFtZSks
CiAgICAgICAgKQogICAgICAgIHByaW50KGYiRElTS19BTEVSVF9TRU5UIGxldmVsPXtuZXd9IHBj
dD17cGN0Oi4xZn0iKQogICAgZWxpZiBuZXcgPT0gMCBhbmQgb2xkID4gMDoKICAgICAgICBzZW5k
X2VtYWlsKAogICAgICAgICAgICBmIlZQU+a1gemHj+aKpeWRiu+9nOejgeebmOS9v+eUqOeOh+aB
ouWkje+9nHtwY3Q6LjFmfSXvvZx7b3MudW5hbWUoKS5ub2RlbmFtZX0iLAogICAgICAgICAgICBm
b3JtYXRfYm9keSgi5qC55YiG5Yy656OB55uY5L2/55So546H5bey5oGi5aSNIiwgdXNhZ2UsIHBj
dCwgIlJFQ09WRVJFRCIpLAogICAgICAgICkKICAgICAgICBwcmludChmIkRJU0tfUkVDT1ZFUllf
U0VOVCBwY3Q9e3BjdDouMWZ9IikKICAgIGVsc2U6CiAgICAgICAgcHJpbnQoZiJESVNLX09LIHBj
dD17cGN0Oi4xZn0gbGV2ZWw9e29sZH0iKQoKICAgIHN0YXRlWyJsZXZlbCJdID0gbmV3CiAgICBz
dGF0ZVsidXBkYXRlZF91dGMiXSA9IGRhdGV0aW1lLm5vdyh0aW1lem9uZS51dGMpLmlzb2Zvcm1h
dCgpCiAgICBzdGF0ZVsibGFzdF9wY3QiXSA9IHJvdW5kKHBjdCwgMikKICAgIHNhdmVfc3RhdGUo
c3RhdGUpCgoKaWYgX19uYW1lX18gPT0gIl9fbWFpbl9fIjoKICAgIHRyeToKICAgICAgICBtYWlu
KCkKICAgIGV4Y2VwdCBFeGNlcHRpb24gYXMgZXhjOgogICAgICAgIHByaW50KGYiU1RPUDoge3R5
cGUoZXhjKS5fX25hbWVfX306IHtleGN9IiwgZmlsZT1fX2ltcG9ydF9fKCJzeXMiKS5zdGRlcnIp
CiAgICAgICAgcmFpc2UgU3lzdGVtRXhpdCgxKQpQWUVPRgpjaG1vZCAwNzU1ICIkVE1QL2h5Mi1k
aXNrLWFsZXJ0LnB5IgoKY2F0ID4iJFRNUC9oeTItZGlzay1hbGVydC5zZXJ2aWNlIiA8PCdFT0Yn
CltVbml0XQpEZXNjcmlwdGlvbj1IWTIgcm9vdCBmaWxlc3lzdGVtIHVzYWdlIGFsZXJ0CldhbnRz
PW5ldHdvcmstb25saW5lLnRhcmdldApBZnRlcj1uZXR3b3JrLW9ubGluZS50YXJnZXQKCltTZXJ2
aWNlXQpUeXBlPW9uZXNob3QKVXNlcj1yb290Ckdyb3VwPXJvb3QKVU1hc2s9MDA3NwpFeGVjU3Rh
cnQ9L3Vzci9iaW4vcHl0aG9uMyAvdXNyL2xvY2FsL3NiaW4vaHkyLWRpc2stYWxlcnQucHkKTm9O
ZXdQcml2aWxlZ2VzPXRydWUKUHJpdmF0ZVRtcD10cnVlClByb3RlY3RTeXN0ZW09ZnVsbApQcm90
ZWN0SG9tZT10cnVlClJlYWRXcml0ZVBhdGhzPS92YXIvbGliL2h5Mi1kaXNrLWFsZXJ0ClJlc3Ry
aWN0QWRkcmVzc0ZhbWlsaWVzPUFGX1VOSVggQUZfSU5FVCBBRl9JTkVUNgpUaW1lb3V0U3RhcnRT
ZWM9NjAKRU9GCgpjYXQgPiIkVE1QL2h5Mi1kaXNrLWFsZXJ0LnRpbWVyIiA8PCdFT0YnCltVbml0
XQpEZXNjcmlwdGlvbj1Ib3VybHkgSFkyIGRpc2sgdXNhZ2UgY2hlY2sKCltUaW1lcl0KT25DYWxl
bmRhcj0qLSotKiAqOjE1OjAwIFVUQwpQZXJzaXN0ZW50PXRydWUKQWNjdXJhY3lTZWM9MW1pbgpS
YW5kb21pemVkRGVsYXlTZWM9Mm1pbgpVbml0PWh5Mi1kaXNrLWFsZXJ0LnNlcnZpY2UKCltJbnN0
YWxsXQpXYW50ZWRCeT10aW1lcnMudGFyZ2V0CkVPRgoKIyBSZWZ1c2UgdG8gb3ZlcndyaXRlIGFu
eSBleGlzdGluZyBub24taWRlbnRpY2FsIGZpbGUuCmluc3RhbGxfZXhhY3QoKSB7CiAgbG9jYWwg
c3JjPSIkMSIgZHN0PSIkMiIgbW9kZT0iJDMiCiAgaWYgW1sgLWUgIiRkc3QiIHx8IC1MICIkZHN0
IiBdXTsgdGhlbgogICAgW1sgLWYgIiRkc3QiICYmICEgLUwgIiRkc3QiIF1dIHx8IGRpZSAiVW5z
YWZlIGV4aXN0aW5nIHBhdGg6ICRkc3QiCiAgICBjbXAgLXMgIiRzcmMiICIkZHN0IiB8fCBkaWUg
IkV4aXN0aW5nIGZpbGUgZGlmZmVyczsgcHJlc2VydmluZyBpdDogJGRzdCIKICBlbHNlCiAgICBp
bnN0YWxsIC1vIHJvb3QgLWcgcm9vdCAtbSAiJG1vZGUiICIkc3JjIiAiJGRzdCIKICBmaQp9Cgpp
bnN0YWxsX2V4YWN0ICIkVE1QL2FwdC1jYWNoZS1jbGVhbi5zaCIgL3Vzci9sb2NhbC9zYmluL2Fw
dC1jYWNoZS1jbGVhbi5zaCAwNzU1Cmluc3RhbGxfZXhhY3QgIiRUTVAvYXB0LWNhY2hlLWNsZWFu
LnNlcnZpY2UiIC9ldGMvc3lzdGVtZC9zeXN0ZW0vYXB0LWNhY2hlLWNsZWFuLnNlcnZpY2UgMDY0
NAppbnN0YWxsX2V4YWN0ICIkVE1QL2FwdC1jYWNoZS1jbGVhbi50aW1lciIgL2V0Yy9zeXN0ZW1k
L3N5c3RlbS9hcHQtY2FjaGUtY2xlYW4udGltZXIgMDY0NAppbnN0YWxsX2V4YWN0ICIkVE1QL2h5
Mi1kaXNrLWFsZXJ0LnB5IiAvdXNyL2xvY2FsL3NiaW4vaHkyLWRpc2stYWxlcnQucHkgMDc1NQpp
bnN0YWxsX2V4YWN0ICIkVE1QL2h5Mi1kaXNrLWFsZXJ0LnNlcnZpY2UiIC9ldGMvc3lzdGVtZC9z
eXN0ZW0vaHkyLWRpc2stYWxlcnQuc2VydmljZSAwNjQ0Cmluc3RhbGxfZXhhY3QgIiRUTVAvaHky
LWRpc2stYWxlcnQudGltZXIiIC9ldGMvc3lzdGVtZC9zeXN0ZW0vaHkyLWRpc2stYWxlcnQudGlt
ZXIgMDY0NAoKaW5zdGFsbCAtZCAtbyByb290IC1nIHJvb3QgLW0gMDcwMCAvdmFyL2xpYi9oeTIt
ZGlzay1hbGVydAoKcHl0aG9uMyAtbSBweV9jb21waWxlIC91c3IvbG9jYWwvc2Jpbi9oeTItZGlz
ay1hbGVydC5weQpzeXN0ZW1kLWFuYWx5emUgdmVyaWZ5IFwKICAvZXRjL3N5c3RlbWQvc3lzdGVt
L2FwdC1jYWNoZS1jbGVhbi5zZXJ2aWNlIFwKICAvZXRjL3N5c3RlbWQvc3lzdGVtL2FwdC1jYWNo
ZS1jbGVhbi50aW1lciBcCiAgL2V0Yy9zeXN0ZW1kL3N5c3RlbS9oeTItZGlzay1hbGVydC5zZXJ2
aWNlIFwKICAvZXRjL3N5c3RlbWQvc3lzdGVtL2h5Mi1kaXNrLWFsZXJ0LnRpbWVyCgpzeXN0ZW1j
dGwgZGFlbW9uLXJlbG9hZApzeXN0ZW1jdGwgZW5hYmxlIC0tbm93IGFwdC1jYWNoZS1jbGVhbi50
aW1lciBoeTItZGlzay1hbGVydC50aW1lcgoKIyBSdW4gQVBUIGNhY2hlIGNsZWFudXAgb25jZSBu
b3c7IG5vIGF1dG9yZW1vdmUgYW5kIG5vIHBhY2thZ2UgcmVtb3ZhbC4Kc3lzdGVtY3RsIHN0YXJ0
IGFwdC1jYWNoZS1jbGVhbi5zZXJ2aWNlCgojIEluaXRpYWxpemUvY2hlY2sgZGlzayBzdGF0ZSBp
bW1lZGlhdGVseS4gU2VuZHMgYW4gYWxlcnQgb25seSBpZiBhbHJlYWR5ID49ODAlLgpzeXN0ZW1j
dGwgc3RhcnQgaHkyLWRpc2stYWxlcnQuc2VydmljZQoKc3lzdGVtY3RsIGlzLWFjdGl2ZSAtLXF1
aWV0IGFwdC1jYWNoZS1jbGVhbi50aW1lcgpzeXN0ZW1jdGwgaXMtZW5hYmxlZCAtLXF1aWV0IGFw
dC1jYWNoZS1jbGVhbi50aW1lcgpzeXN0ZW1jdGwgaXMtYWN0aXZlIC0tcXVpZXQgaHkyLWRpc2st
YWxlcnQudGltZXIKc3lzdGVtY3RsIGlzLWVuYWJsZWQgLS1xdWlldCBoeTItZGlzay1hbGVydC50
aW1lcgoKZWNobwplY2hvICJQT1NUSU5TVEFMTF9BRERPTl9SRUFEWSIKZWNobyAiQVBUIGNhY2hl
OiBjbGVhbiArIGF1dG9jbGVhbiBub3cgYW5kIHdlZWtseTsgbm8gYXV0b3JlbW92ZS4iCmVjaG8g
IkRpc2sgYWxlcnQ6IGhvdXJseTsgd2FybmluZyA4MCUsIGNyaXRpY2FsIDkwJSwgcmVjb3Zlcnkg
PD03NSUuIgplY2hvICJNYWlsIHNldHRpbmdzL3Rva2VuOiByZXVzZWQgZnJvbSB0aGUgaW5zdGFs
bGVkIFI1IG1vbml0b3I7IHRva2VuIG5vdCBkaXNwbGF5ZWQuIgplY2hvICJSNSB0cmFmZmljIG1v
bml0b3IgbG9nIHJvdGF0aW9uOiBleGlzdGluZyAxTUIgLyA0IGJhY2t1cHMuIgplY2hvICJOZXh0
OiBvcHRpb25hbGx5IHJ1biBzdWRvIHB5dGhvbjMgL3Vzci9sb2NhbC9zYmluL2h5Mi1kaXNrLWFs
ZXJ0LnB5IC0tdGVzdC1lbWFpbCIK
# PAYLOAD_ADDON_END
# PAYLOAD_GUARD_START
IyEvdXNyL2Jpbi9weXRob24zCiIiIlI2IGd1YXJkOiBjb25zZXJ2YXRpdmUgbG9jYWwgVFggY291
bnRlcnMsIFVUQyArIFBhY2lmaWMgbW9udGhseSB3aW5kb3dzLiIiIgppbXBvcnQgYXJncGFyc2Us
IGZjbnRsLCBqc29uLCBvcywgcmUsIHN0YXQsIHN1YnByb2Nlc3MsIHN5cywgdGVtcGZpbGUsIHRp
bWUsIHJ1bnB5CmZyb20gZGF0ZXRpbWUgaW1wb3J0IGRhdGV0aW1lLCB0aW1lem9uZQpmcm9tIHBh
dGhsaWIgaW1wb3J0IFBhdGgKZnJvbSB6b25laW5mbyBpbXBvcnQgWm9uZUluZm8KTElNSVQ9MTkw
XzAwMF8wMDBfMDAwClBUPVpvbmVJbmZvKCdBbWVyaWNhL0xvc19BbmdlbGVzJykKQ09ORklHPVBh
dGgoJy9ldGMvaHkyLWVncmVzcy1ndWFyZC9jb25maWcuanNvbicpClNUQVRFPVBhdGgoJy92YXIv
bGliL2h5Mi1lZ3Jlc3MtZ3VhcmQvc3RhdGUuanNvbicpCkxPQ0s9U1RBVEUucGFyZW50LydndWFy
ZC5sb2NrJwoKZGVmIHJlcXVpcmUob2ssbXNnKToKICAgIGlmIG5vdCBvazogcmFpc2UgUnVudGlt
ZUVycm9yKG1zZykKZGVmIHByaXZhdGVfanNvbihwKToKICAgIHJlcXVpcmUobm90IHAuaXNfc3lt
bGluaygpIGFuZCBwLmlzX2ZpbGUoKSxmJ01pc3NpbmcvdW5zYWZlIHtwfScpCiAgICBzdD1wLnN0
YXQoKTsgcmVxdWlyZShzdC5zdF91aWQ9PTAgYW5kIHN0YXQuU19JTU9ERShzdC5zdF9tb2RlKT09
MG82MDAsZidVbnNhZmUgcGVybWlzc2lvbnMge3B9JykKICAgIHJldHVybiBqc29uLmxvYWRzKHAu
cmVhZF90ZXh0KCkpCmRlZiBzYXZlKHAscyk6CiAgICByZXF1aXJlKG5vdCBwLmlzX3N5bWxpbmso
KSxmJ1Vuc2FmZSBzdGF0ZSB7cH0nKQogICAgZmQsdG1wPXRlbXBmaWxlLm1rc3RlbXAoZGlyPXAu
cGFyZW50LHByZWZpeD0nLnN0YXRlLScpCiAgICB0cnk6CiAgICAgICAgd2l0aCBvcy5mZG9wZW4o
ZmQsJ3cnKSBhcyBmOgogICAgICAgICAgICBqc29uLmR1bXAocyxmLGVuc3VyZV9hc2NpaT1GYWxz
ZSk7IGYud3JpdGUoJ1xuJyk7IGYuZmx1c2goKTsgb3MuZnN5bmMoZi5maWxlbm8oKSkKICAgICAg
ICBvcy5yZXBsYWNlKHRtcCxwKQogICAgICAgIGQ9b3Mub3BlbihwLnBhcmVudCxvcy5PX0RJUkVD
VE9SWSkKICAgICAgICB0cnk6IG9zLmZzeW5jKGQpCiAgICAgICAgZmluYWxseTogb3MuY2xvc2Uo
ZCkKICAgIGZpbmFsbHk6CiAgICAgICAgaWYgb3MucGF0aC5leGlzdHModG1wKTogb3MudW5saW5r
KHRtcCkKZGVmIG1vbnRocyhub3cpOiByZXR1cm4geyd1dGMnOm5vdy5hc3RpbWV6b25lKHRpbWV6
b25lLnV0Yykuc3RyZnRpbWUoJyVZLSVtJyksJ3BhY2lmaWMnOm5vdy5hc3RpbWV6b25lKFBUKS5z
dHJmdGltZSgnJVktJW0nKX0KZGVmIGFkdmFuY2Uob2xkLGtleXMsYm9vdCxyYXcsc2VlZD0wKToK
ICAgIGlmIG9sZCBpcyBOb25lOiByZXR1cm4ge2s6eydtb250aCc6bSwndHgnOm1heChyYXcsc2Vl
ZCl9IGZvciBrLG0gaW4ga2V5cy5pdGVtcygpfQogICAgZGVsdGE9cmF3LW9sZFsncmF3J10gaWYg
b2xkWydib290J109PWJvb3QgYW5kIHJhdz49b2xkWydyYXcnXSBlbHNlIHJhdwogICAgcmVzdWx0
PXt9CiAgICBmb3IgayxtIGluIGtleXMuaXRlbXMoKToKICAgICAgICBwcmlvcj1vbGRbJ3dpbmRv
d3MnXVtrXTsgcmVxdWlyZShtPj1wcmlvclsnbW9udGgnXSwnQ2xvY2sgd2VudCBiYWNrd2FyZCBh
Y3Jvc3MgbW9udGg7IHJlZnVzaW5nIHRvIHJlc2V0JykKICAgICAgICBuPXByaW9yWyd0eCddK2Rl
bHRhIGlmIG09PXByaW9yWydtb250aCddIGVsc2UgZGVsdGEKICAgICAgICBpZiBrPT0ndXRjJzog
bj1tYXgobixzZWVkKQogICAgICAgIHJlc3VsdFtrXT17J21vbnRoJzptLCd0eCc6bn0KICAgIHJl
dHVybiByZXN1bHQKCmRlZiB2YWxpZGF0ZShzLGMpOgogICAgcmVxdWlyZShzLmdldCgnc2NoZW1h
Jyk9PTIgYW5kIHMuZ2V0KCdpZCcpPT1jWydpZCddIGFuZCBzLmdldCgnaWZhY2UnKT09Y1snaWZh
Y2UnXSwnR3VhcmQgc3RhdGUgYmluZGluZyBtaXNtYXRjaCcpCiAgICByZXF1aXJlKHR5cGUocy5n
ZXQoJ3JhdycpKSBpcyBpbnQgYW5kIHNbJ3JhdyddPj0wIGFuZCBpc2luc3RhbmNlKHMuZ2V0KCdi
b290Jyksc3RyKSwnSW52YWxpZCBjb3VudGVyIHN0YXRlJykKICAgIHJlcXVpcmUoc2V0KHMuZ2V0
KCd3aW5kb3dzJyx7fSkpPT17J3V0YycsJ3BhY2lmaWMnfSwnSW52YWxpZCB3aW5kb3cgc3RhdGUn
KQogICAgZm9yIHcgaW4gc1snd2luZG93cyddLnZhbHVlcygpOgogICAgICAgIHJlcXVpcmUocmUu
ZnVsbG1hdGNoKHInXGR7NH0tKDBbMS05XXwxWzAtMl0pJyx3LmdldCgnbW9udGgnLCcnKSkgYW5k
IHR5cGUody5nZXQoJ3R4JykpIGlzIGludCBhbmQgd1sndHgnXT49MCwnSW52YWxpZCBtb250aGx5
IHRvdGFsJykKICAgIHJlcXVpcmUoaXNpbnN0YW5jZShzLmdldCgnbm90aWZpZWQnKSxsaXN0KSBh
bmQgYWxsKGlzaW5zdGFuY2UoeCxzdHIpIGZvciB4IGluIHNbJ25vdGlmaWVkJ10pLCdJbnZhbGlk
IG5vdGlmaWNhdGlvbiBzdGF0ZScpCgpkZWYgc2FtcGxlKGMsbm93KToKICAgIGk9Y1snaWZhY2Un
XTsgcmVxdWlyZShyZS5mdWxsbWF0Y2gocidbQS1aYS16MC05Xy4tXXsxLDE1fScsaSkgYW5kIGkh
PSdsbycsJ0ludmFsaWQgTklDJykKICAgIHJhdz1pbnQoUGF0aCgnL3N5cy9jbGFzcy9uZXQnLGks
J3N0YXRpc3RpY3MvdHhfYnl0ZXMnKS5yZWFkX3RleHQoKSk7IHJlcXVpcmUocmF3Pj0wLCdJbnZh
bGlkIGxpdmUgVFgnKQogICAgYm9vdD1QYXRoKCcvcHJvYy9zeXMva2VybmVsL3JhbmRvbS9ib290
X2lkJykucmVhZF90ZXh0KCkuc3RyaXAoKQogICAgcmV0dXJuIHJhdyxib290CgpkZWYgdm5zZWVk
KGMsbm93KToKICAgIGo9anNvbi5sb2FkcyhzdWJwcm9jZXNzLmNoZWNrX291dHB1dChbJ3Zuc3Rh
dCcsJy0tanNvbicsJ20nLCcyNScsJy1pJyxjWydpZmFjZSddXSx0aW1lb3V0PTUpKQogICAgcmVx
dWlyZShzdHIoai5nZXQoJ2pzb252ZXJzaW9uJykpPT0nMicsJ1VuZXhwZWN0ZWQgdm5TdGF0IEpT
T04gdmVyc2lvbicpCiAgICBpZmFjZT1uZXh0KHggZm9yIHggaW4galsnaW50ZXJmYWNlcyddIGlm
IHhbJ25hbWUnXT09Y1snaWZhY2UnXSkKICAgIHJlcXVpcmUoLTEyMDw9bm93LnRpbWVzdGFtcCgp
LWludChpZmFjZVsndXBkYXRlZCddWyd0aW1lc3RhbXAnXSk8PTEyMDAsJ1N0YWxlIHZuU3RhdCBk
YXRhJykKICAgIHJvdz1uZXh0KCh4IGZvciB4IGluIGlmYWNlWyd0cmFmZmljJ11bJ21vbnRoJ10g
aWYgeFsnZGF0ZSddWyd5ZWFyJ109PW5vdy55ZWFyIGFuZCB4WydkYXRlJ11bJ21vbnRoJ109PW5v
dy5tb250aCksTm9uZSkKICAgIHJlcXVpcmUocm93IGlzIG5vdCBOb25lIGFuZCB0eXBlKHJvdy5n
ZXQoJ3R4JykpIGlzIGludCBhbmQgcm93Wyd0eCddPj0wLCdObyBjdXJyZW50LW1vbnRoIHZuU3Rh
dCBUWCcpCiAgICByZXR1cm4gcm93Wyd0eCddCgpkZWYgbm90aWZ5KGMsc3ViamVjdCxib2R5LHRp
bWVvdXQ9MTIpOgogICAgIyBTYW1lIGF1dGhlbnRpY2F0ZWQgQ2xvdWRmbGFyZSBzZW5kZXIvcmVj
aXBpZW50IGFuZCByb290LW9ubHkgdG9rZW4gYXMgUjUsIHZpYSB0ZXN0ZWQgYWRkLW9uLgogICAg
cD1zdWJwcm9jZXNzLnJ1bihbJy91c3IvYmluL3B5dGhvbjMnLCctYycsImltcG9ydCBydW5weSxz
eXM7IHJ1bnB5LnJ1bl9wYXRoKCcvdXNyL2xvY2FsL3NiaW4vaHkyLWRpc2stYWxlcnQucHknKVsn
c2VuZF9lbWFpbCddKHN5cy5hcmd2WzFdLHN5cy5hcmd2WzJdKSIsc3ViamVjdCsn772cJytjWyds
YWJlbCddLGJvZHldLHRpbWVvdXQ9dGltZW91dCxjaGVjaz1UcnVlKQoKZGVmIGNoZWNrKG1vZGUp
OgogICAgYz1wcml2YXRlX2pzb24oQ09ORklHKTsgcmVxdWlyZShjLmdldCgnc2NoZW1hJyk9PTIg
YW5kIGMuZ2V0KCdsaW1pdCcpPT1MSU1JVCwnSW52YWxpZCBndWFyZCBjb25maWcnKQogICAgcmVx
dWlyZShub3QgU1RBVEUucGFyZW50LmlzX3N5bWxpbmsoKSBhbmQgU1RBVEUucGFyZW50LmlzX2Rp
cigpIGFuZCBTVEFURS5wYXJlbnQuc3RhdCgpLnN0X3VpZD09MCBhbmQgc3RhdC5TX0lNT0RFKFNU
QVRFLnBhcmVudC5zdGF0KCkuc3RfbW9kZSk9PTBvNzAwLCdVbnNhZmUgZ3VhcmQgc3RhdGUgZGly
ZWN0b3J5JykKICAgIGZkPW9zLm9wZW4oTE9DSyxvcy5PX1JEV1J8b3MuT19DUkVBVHxvcy5PX05P
Rk9MTE9XLDBvNjAwKQogICAgd2l0aCBvcy5mZG9wZW4oZmQsJ2ErJykgYXMgbDoKICAgICAgICBz
dD1vcy5mc3RhdChsLmZpbGVubygpKTsgcmVxdWlyZShzdGF0LlNfSVNSRUcoc3Quc3RfbW9kZSkg
YW5kIHN0LnN0X3VpZD09MCBhbmQgc3RhdC5TX0lNT0RFKHN0LnN0X21vZGUpPT0wbzYwMCwnVW5z
YWZlIGd1YXJkIGxvY2snKQogICAgICAgIGZjbnRsLmZsb2NrKGwsZmNudGwuTE9DS19FWCkKICAg
ICAgICBvbGQ9cHJpdmF0ZV9qc29uKFNUQVRFKSBpZiBTVEFURS5leGlzdHMoKSBvciBTVEFURS5p
c19zeW1saW5rKCkgZWxzZSBOb25lCiAgICAgICAgaWYgb2xkIGlzIG5vdCBOb25lOiB2YWxpZGF0
ZShvbGQsYykKICAgICAgICBpZiBtb2RlPT0nc3RhdHVzJzoKICAgICAgICAgICAgcmVxdWlyZShv
bGQgaXMgbm90IE5vbmUsJ05vIGd1YXJkIHN0YXRlJyk7IHByaW50KGpzb24uZHVtcHMob2xkLGVu
c3VyZV9hc2NpaT1GYWxzZSxpbmRlbnQ9MikpOyByZXR1cm4KICAgICAgICByZXF1aXJlKG9sZCBp
cyBub3QgTm9uZSBvciBtb2RlPT0naW5pdCcsJ01pc3Npbmcgc3RhdGU7IGRvIG5vdCBzaWxlbnRs
eSByZXNldCBxdW90YScpCiAgICAgICAgbm93PWRhdGV0aW1lLm5vdyh0aW1lem9uZS51dGMpOyBr
ZXlzPW1vbnRocyhub3cpOyByYXcsYm9vdD1zYW1wbGUoYyxub3cpCiAgICAgICAgc2VlZD0wOyBz
dGFtcD0wIGlmIG9sZCBpcyBOb25lIGVsc2Ugb2xkLmdldCgncmVjb25jaWxlZCcsMCkKICAgICAg
ICBpZiBvbGQgaXMgTm9uZToKICAgICAgICAgICAgYnRpbWU9aW50KG5leHQoeC5zcGxpdCgpWzFd
IGZvciB4IGluIFBhdGgoJy9wcm9jL3N0YXQnKS5yZWFkX3RleHQoKS5zcGxpdGxpbmVzKCkgaWYg
eC5zdGFydHN3aXRoKCdidGltZSAnKSkpCiAgICAgICAgICAgIHJlcXVpcmUobW9udGhzKGRhdGV0
aW1lLmZyb210aW1lc3RhbXAoYnRpbWUsdGltZXpvbmUudXRjKSk9PWtleXMsJ0luaXRpYWwgYm9v
dCBjcm9zc2VzIG1vbnRoIGJvdW5kYXJ5OyBtYW51YWwgYmFzZWxpbmUgcmVxdWlyZWQnKQogICAg
ICAgICAgICByZXF1aXJlKGtleXNbJ3V0YyddPT1rZXlzWydwYWNpZmljJ10sJ0luaXRpYWwgVVRD
L1BhY2lmaWMgbW9udGggbWlzbWF0Y2g7IGluc3RhbGwgYWZ0ZXIgYm90aCBtb250aHMgcm9sbCBv
dmVyJykKICAgICAgICAgICAgc2VlZD12bnNlZWQoYyxub3cpOyBzdGFtcD1pbnQodGltZS50aW1l
KCkpCiAgICAgICAgZWxpZiBtb2RlIT0nZ2F0ZScgYW5kIChpbnQodGltZS50aW1lKCkpLXN0YW1w
Pj02MCBvciBib290IT1vbGRbJ2Jvb3QnXSBvciByYXc8b2xkWydyYXcnXSk6CiAgICAgICAgICAg
IHRyeTogc2VlZD12bnNlZWQoYyxub3cpOyBzdGFtcD1pbnQodGltZS50aW1lKCkpCiAgICAgICAg
ICAgIGV4Y2VwdCBFeGNlcHRpb24gYXMgZTogcHJpbnQoJ3ZuU3RhdCByZWNvbmNpbGlhdGlvbiB1
bmF2YWlsYWJsZTsgbGl2ZSBjb3VudGVyIGNvbnRpbnVlczonLHR5cGUoZSkuX19uYW1lX18sZmx1
c2g9VHJ1ZSkKICAgICAgICBpZiBvbGQgaXMgbm90IE5vbmUgYW5kIChib290IT1vbGRbJ2Jvb3Qn
XSBvciByYXc8b2xkWydyYXcnXSk6IHByaW50KCdDT1VOVEVSX0VQT0NIX0NIQU5HRTsgcmV0YWlu
ZWQgcHJpb3IgbW9udGhseSB0b3RhbHMnLGZsdXNoPVRydWUpCiAgICAgICAgd2luZG93cz1hZHZh
bmNlKG9sZCxrZXlzLGJvb3QscmF3LHNlZWQpCiAgICAgICAgdHJpcHBlZD1baysnOicrdlsnbW9u
dGgnXSBmb3Igayx2IGluIHdpbmRvd3MuaXRlbXMoKSBpZiB2Wyd0eCddPj1MSU1JVF0KICAgICAg
ICBub3RpZmllZD1saXN0KG9sZC5nZXQoJ25vdGlmaWVkJyxbXSkpWy0xMjpdIGlmIG9sZCBlbHNl
IFtdCiAgICAgICAgcz17J3NjaGVtYSc6MiwnaWQnOmNbJ2lkJ10sJ2lmYWNlJzpjWydpZmFjZSdd
LCdib290Jzpib290LCdyYXcnOnJhdywnd2luZG93cyc6d2luZG93cywnbGltaXQnOkxJTUlULCd0
cmlwcGVkJzp0cmlwcGVkLCdub3RpZmllZCc6bm90aWZpZWQsJ3JlY29uY2lsZWQnOnN0YW1wLCd1
cGRhdGVkJzpub3cuaXNvZm9ybWF0KCl9CiAgICAgICAgc2F2ZShTVEFURSxzKQogICAgICAgIGlm
IG1vZGU9PSdnYXRlJzogcmVxdWlyZShub3QgdHJpcHBlZCwnMTkwIEdCIG1vbnRobHkgbGltaXQg
cmVhY2hlZDsgSFkyIHN0YXJ0IGRlbmllZCcpOyByZXR1cm4KICAgICAgICBpZiBub3QgdHJpcHBl
ZDogcmV0dXJuCiAgICAgICAgcHJpbnQoJ0VHUkVTU19MSU1JVDogJytqc29uLmR1bXBzKHdpbmRv
d3MpLGZsdXNoPVRydWUpCiAgICAgICAgIyBEbyBub3QgbGV0IGVtYWlsIG9yIGEgZmFpbGVkIHN0
b3AgYmxvY2sgdGhlIHNodXRkb3duIHJlcXVlc3QuCiAgICAgICAgdHJ5OiBzdWJwcm9jZXNzLnJ1
bihbJ3N5c3RlbWN0bCcsJ3N0b3AnLCdoeXN0ZXJpYS1zZXJ2ZXIuc2VydmljZSddLHRpbWVvdXQ9
OCxjaGVjaz1GYWxzZSkKICAgICAgICBleGNlcHQgRXhjZXB0aW9uIGFzIGU6IHByaW50KCdTdG9w
OicsdHlwZShlKS5fX25hbWVfXyxmbHVzaD1UcnVlKQogICAgICAgIHRyeToKICAgICAgICAgICAg
aWYgYW55KGsgbm90IGluIG5vdGlmaWVkIGZvciBrIGluIHRyaXBwZWQpOgogICAgICAgICAgICAg
ICAgYm9keT0n5pyI5bqm5pys5py6VFjovr7liLAxOTBHQuWFs+acuumYiOWAvOOAglxuJysgJ1xu
Jy5qb2luKGYne2t9IHt2WyJtb250aCJdfToge3ZbInR4Il0vMWU5Oi4zZn0gR0InIGZvciBrLHYg
aW4gd2luZG93cy5pdGVtcygpKSsnXG7ku4XkuLrmnKzmnLrorqHmlbDvvIzpnZ7kupHotKbljZXj
gILkuLTml7ZJUOWPr+iDveaUueWPmOOAgicKICAgICAgICAgICAgICAgIG5vdGlmeShjLCdWUFPm
tYHph4/miqXlkYrvvZwxOTBHQuiHquWKqOWFs+acuicsYm9keSkKICAgICAgICAgICAgICAgIHNb
J25vdGlmaWVkJ109c29ydGVkKHNldChub3RpZmllZCt0cmlwcGVkKSlbLTEyOl07IHNhdmUoU1RB
VEUscykKICAgICAgICBleGNlcHQgRXhjZXB0aW9uIGFzIGU6IHByaW50KCdTaHV0ZG93biBub3Rp
ZmljYXRpb24gbm90IGNvbmZpcm1lZDonLHR5cGUoZSkuX19uYW1lX18sZmx1c2g9VHJ1ZSkKICAg
ICAgICBmaW5hbGx5OiBzdWJwcm9jZXNzLnJ1bihbJ3N5c3RlbWN0bCcsJy0tbm8tYmxvY2snLCdw
b3dlcm9mZiddLHRpbWVvdXQ9MTAsY2hlY2s9VHJ1ZSkKICAgICAgICBpZiBtb2RlPT0naW5pdCc6
IHJhaXNlIFJ1bnRpbWVFcnJvcignMTkwIEdCIHRocmVzaG9sZCBhbHJlYWR5IHJlYWNoZWQ7IHNo
dXRkb3duIHJlcXVlc3RlZCcpCgpkZWYgc2VsZnRlc3QoKToKICAgIGtleXM9eyd1dGMnOicyMDI2
LTEyJywncGFjaWZpYyc6JzIwMjYtMTInfQogICAgZGVmIGNrKGFjdHVhbCxleHBlY3RlZCk6IHJl
cXVpcmUoYWN0dWFsPT1leHBlY3RlZCxmJ1Rlc3QgZmFpbHVyZSB7YWN0dWFsIXJ9ICE9IHtleHBl
Y3RlZCFyfScpCiAgICBhPWFkdmFuY2UoTm9uZSxrZXlzLCdiJywxMDAsMTIwKTsgY2soYVsndXRj
J11bJ3R4J10sMTIwKTsgY2soYVsncGFjaWZpYyddWyd0eCddLDEyMCkKICAgIHM9eyd3aW5kb3dz
JzphLCdib290JzonYicsJ3Jhdyc6MTAwfQogICAgYT1hZHZhbmNlKHMsa2V5cywnYicsMTUwKTsg
Y2soYVsndXRjJ11bJ3R4J10sMTcwKTsgY2soYVsncGFjaWZpYyddWyd0eCddLDE3MCkKICAgIGE9
YWR2YW5jZShzLGtleXMsJ25ldycsMjApOyBjayhhWyd1dGMnXVsndHgnXSwxNDApCiAgICBhPWFk
dmFuY2UocyxrZXlzLCdiJyw1KTsgY2soYVsndXRjJ11bJ3R4J10sMTI1KQogICAgYT1hZHZhbmNl
KHMseyd1dGMnOicyMDI3LTAxJywncGFjaWZpYyc6JzIwMjYtMTInfSwnYicsMTUwKTsgY2soYVsn
dXRjJ11bJ3R4J10sNTApOyBjayhhWydwYWNpZmljJ11bJ3R4J10sMTcwKQogICAgYT1hZHZhbmNl
KHMsa2V5cywnYicsMTUwLDE5MCk7IGNrKGFbJ3V0YyddWyd0eCddLDE5MCk7IGNrKGFbJ3BhY2lm
aWMnXVsndHgnXSwxNzApCiAgICBhPWFkdmFuY2Uoeyd3aW5kb3dzJzp7azp7J21vbnRoJzptLCd0
eCc6TElNSVQtMX0gZm9yIGssbSBpbiBrZXlzLml0ZW1zKCl9LCdib290JzonYicsJ3Jhdyc6MTB9
LGtleXMsJ2InLDExKTsgY2soYVsndXRjJ11bJ3R4J10sTElNSVQpCiAgICB0cnk6IGFkdmFuY2Uo
cyx7J3V0Yyc6JzIwMjYtMTEnLCdwYWNpZmljJzonMjAyNi0xMid9LCdiJywxNTApCiAgICBleGNl
cHQgUnVudGltZUVycm9yOiBwYXNzCiAgICBlbHNlOiByYWlzZSBSdW50aW1lRXJyb3IoJ0Nsb2Nr
IHJldmVyc2FsIG5vdCByZWplY3RlZCcpCiAgICBjayhtb250aHMoZGF0ZXRpbWUoMjAyNywxLDEs
MSx0emluZm89dGltZXpvbmUudXRjKSkseyd1dGMnOicyMDI3LTAxJywncGFjaWZpYyc6JzIwMjYt
MTInfSkKICAgIGNrKG1vbnRocyhkYXRldGltZSgyMDI3LDEsMSw5LHR6aW5mbz10aW1lem9uZS51
dGMpKSx7J3V0Yyc6JzIwMjctMDEnLCdwYWNpZmljJzonMjAyNy0wMSd9KQogICAgY2sobW9udGhz
KGRhdGV0aW1lKDIwMjcsNywxLDcsdHppbmZvPXRpbWV6b25lLnV0YykpLHsndXRjJzonMjAyNy0w
NycsJ3BhY2lmaWMnOicyMDI3LTA3J30pCiAgICBwcmludCgnR1VBUkRfU0VMRl9URVNUIFBBU1Mn
KQppZiBfX25hbWVfXz09J19fbWFpbl9fJzoKICAgIHA9YXJncGFyc2UuQXJndW1lbnRQYXJzZXIo
KTsgcC5hZGRfYXJndW1lbnQoJ21vZGUnLGNob2ljZXM9Wydpbml0JywncnVuJywnZ2F0ZScsJ3N0
YXR1cycsJ3NlbGYtdGVzdCddKTsgYT1wLnBhcnNlX2FyZ3MoKQogICAgdHJ5OgogICAgICAgIGlm
IGEubW9kZT09J3NlbGYtdGVzdCc6IHNlbGZ0ZXN0KCkKICAgICAgICBlbHNlOiBjaGVjayhhLm1v
ZGUpCiAgICBleGNlcHQgRXhjZXB0aW9uIGFzIGU6CiAgICAgICAgcHJpbnQoJ0dVQVJEX0ZBSUxF
RDonLHR5cGUoZSkuX19uYW1lX18sc3RyKGUpIGlmIGlzaW5zdGFuY2UoZSxSdW50aW1lRXJyb3Ip
IGVsc2UgJ0luc3BlY3Qgc3RhdGUvc3lzdGVtIGxvZ3MnLGZpbGU9c3lzLnN0ZGVycixmbHVzaD1U
cnVlKQogICAgICAgIGlmIGEubW9kZT09J3J1bic6CiAgICAgICAgICAgICMgQ291bnRlci9zdGF0
ZSBmYWlsdXJlIGlzIG5vdCBncm91bmRzIHRvIHBvd2VyIG9mZiwgYnV0IGRvIG5vdCBrZWVwIHBy
b3h5aW5nIHVubWV0ZXJlZC4KICAgICAgICAgICAgc3VicHJvY2Vzcy5ydW4oWydzeXN0ZW1jdGwn
LCctLW5vLWJsb2NrJywnc3RvcCcsJ2h5c3RlcmlhLXNlcnZlci5zZXJ2aWNlJ10sY2hlY2s9RmFs
c2UsdGltZW91dD0xMCkKICAgICAgICBzeXMuZXhpdCgxKQo=
# PAYLOAD_GUARD_END
# PAYLOAD_SERVICE_START
W1VuaXRdCkRlc2NyaXB0aW9uPUhZMiBsb2NhbCAxOTAgR0IgZWdyZXNzIHNodXRkb3duIGd1YXJk
CkFmdGVyPWxvY2FsLWZzLnRhcmdldCB2bnN0YXQuc2VydmljZQpbU2VydmljZV0KVHlwZT1vbmVz
aG90ClVzZXI9cm9vdApVTWFzaz0wMDc3ClN0YXRlRGlyZWN0b3J5PWh5Mi1lZ3Jlc3MtZ3VhcmQK
U3RhdGVEaXJlY3RvcnlNb2RlPTA3MDAKRXhlY1N0YXJ0PS91c3IvYmluL3B5dGhvbjMgL3Vzci9s
b2NhbC9zYmluL2h5Mi1lZ3Jlc3MtZ3VhcmQucHkgcnVuClRpbWVvdXRTdGFydFNlYz01NQo=
# PAYLOAD_SERVICE_END
# PAYLOAD_TIMER_START
W1VuaXRdCkRlc2NyaXB0aW9uPUNoZWNrIG1vbnRobHkgbGl2ZSBUWCBldmVyeSB0ZW4gc2Vjb25k
cwpbVGltZXJdCk9uQm9vdFNlYz01cwpPblVuaXRJbmFjdGl2ZVNlYz0xMHMKQWNjdXJhY3lTZWM9
MXMKVW5pdD1oeTItZWdyZXNzLWd1YXJkLnNlcnZpY2UKW0luc3RhbGxdCldhbnRlZEJ5PXRpbWVy
cy50YXJnZXQK
# PAYLOAD_TIMER_END
# PAYLOAD_GATE_START
W1NlcnZpY2VdCkV4ZWNTdGFydFByZT0rL3Vzci9iaW4vcHl0aG9uMyAvdXNyL2xvY2FsL3NiaW4v
aHkyLWVncmVzcy1ndWFyZC5weSBnYXRlCg==
# PAYLOAD_GATE_END
# PAYLOAD_WORKER_START
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIEdlbmVyYXRlZCByZW1vdGUgd29ya2VyLiBSb290IG9ubHk7
IG5vIGNsb3VkIEFQSSBjYWxscyBvciBjaGFuZ2VzIHRvIFNTSC4Kc2V0IC1FZXVvIHBpcGVmYWls
CnNldCAreAp1bWFzayAwNzcKSUQ9QElEQApQUk9KRUNUPUBQUk9KRUNUQApaT05FPUBaT05FQApO
QU1FPUBOQU1FQApJUD1ASVBACkxBQkVMPUBMQUJFTEAKUjVfU0hBPUBSNV9TSEFACk1PREU9JHsx
Oi1wbGFufQpbWyAkTU9ERSA9PSBwbGFuIHx8ICRNT0RFID09IGFwcGx5IF1dIHx8IHsgZWNobyAn
VXNhZ2U6IHdvcmtlci5zaCBwbGFufGFwcGx5JzsgZXhpdCAyOyB9CltbICRFVUlEID09IDAgXV0g
fHwgeyBlY2hvICdVc2Ugc3Vkbyc7IGV4aXQgMjsgfQpbWyAkIyAtZXEgMSBdXSB8fCBleGl0IDIK
VE1QPSQobWt0ZW1wIC1kKQpPV05FRD0wOyBHVUFSREVEPTA7IFNUQUdFPXByZWZsaWdodDsgUlVO
TE9HPScnCmZpbmlzaCgpeyBsb2NhbCByYz0kPzsgdHJhcCAtIEVYSVQ7IHNldCArZTsgaWYgKCgg
cmMhPTAgKSk7IHRoZW4KICBwcmludGYgJ1I2IEZBSUxFRCBzdGFnZT0lcyByYz0lc1xuJyAiJFNU
QUdFIiAiJHJjIiA+JjIKICBpZiBbWyAtbiAkUlVOTE9HIF1dOyB0aGVuIHByaW50ZiAnJXMgRkFJ
TEVEICVzIHJjPSVzXG4nICIkKGRhdGUgLXUgKyVGVCVUWikiICIkU1RBR0UiICIkcmMiID4+ICIk
UlVOTE9HIjsgZmkKICBpZiAoKCBPV05FRCAmJiAhIEdVQVJERUQgKSk7IHRoZW4gc3lzdGVtY3Rs
IC0tbm8tYmxvY2sgc3RvcCBoeXN0ZXJpYS1zZXJ2ZXIuc2VydmljZSA+L2Rldi9udWxsIDI+JjEg
fHwgOjsgZWNobyAnUjYgc3RvcHBlZCBpdHMgb3duIEhZMiBzZXJ2aWNlOiBndWFyZCBub3QgdmVy
aWZpZWQuIE5vIGJsaW5kIHJlaW5zdGFsbC4nID4mMjsgZmkKZmk7IHJtIC1yZiAtLSAiJFRNUCI7
IGV4aXQgIiRyYyI7IH0KdHJhcCBmaW5pc2ggRVhJVApzdGFnZSgpeyBTVEFHRT0kMTsgcHJpbnRm
ICdbUjZdICVzXG4nICIkU1RBR0UiOyBpZiBbWyAtbiAkUlVOTE9HIF1dOyB0aGVuIHByaW50ZiAn
JXMgU1RBUlQgJXNcbicgIiQoZGF0ZSAtdSArJUZUJVRaKSIgIiRTVEFHRSIgPj4gIiRSVU5MT0ci
OyBmaTsgfQpwcml2YXRlX2RpcigpeyBbWyAhIC1MICIkMSIgXV0gJiYgaW5zdGFsbCAtZCAtbSAw
NzAwIC1vIHJvb3QgLWcgcm9vdCAtLSAiJDEiICYmIFtbICQoc3RhdCAtYyAnJXU6JWEnICIkMSIp
ID09IDA6NzAwIF1dOyB9Cmluc3RhbGxfZXhhY3QoKXsgbG9jYWwgc3JjPSQxIGRzdD0kMiBtb2Rl
PSQzOyBpZiBbWyAtZSAkZHN0IHx8IC1MICRkc3QgXV07IHRoZW4gW1sgLWYgJGRzdCAmJiAhIC1M
ICRkc3QgJiYgJChzdGF0IC1jICV1ICIkZHN0IikgPT0gMCBdXSAmJiBjbXAgLXMgIiRzcmMiICIk
ZHN0IiAmJiBbWyAkKHN0YXQgLWMgJWEgIiRkc3QiKSA9PSAiJHttb2RlIzB9IiBdXSB8fCB7IGVj
aG8gIlNUT1AgY29uZmxpY3RpbmcgJGRzdCIgPiYyOyByZXR1cm4gMTsgfTsgZWxzZSBpbnN0YWxs
IC1vIHJvb3QgLWcgcm9vdCAtbSAiJG1vZGUiICIkc3JjIiAiJGRzdCI7IGZpOyB9CiMgRGVjb2Rl
IG9ubHkgcHJpdmF0ZSB0ZW1wb3JhcnkgZmlsZXM7IHZlcmlmeSBSNSBjb3B5LgpiYXNlNjQgLWQg
PiIkVE1QL3I1LnNoIiA8PCdCNjRfUjUnCkBSNV9CNjRACkI2NF9SNQpiYXNlNjQgLWQgPiIkVE1Q
L2FkZG9uLnNoIiA8PCdCNjRfQURET04nCkBBRERPTl9CNjRACkI2NF9BRERPTgpiYXNlNjQgLWQg
PiIkVE1QL2d1YXJkLnB5IiA8PCdCNjRfR1VBUkQnCkBHVUFSRF9CNjRACkI2NF9HVUFSRApiYXNl
NjQgLWQgPiIkVE1QL2h5Mi1lZ3Jlc3MtZ3VhcmQuc2VydmljZSIgPDwnQjY0X1NFUlZJQ0UnCkBT
RVJWSUNFX0I2NEAKQjY0X1NFUlZJQ0UKYmFzZTY0IC1kID4iJFRNUC9oeTItZWdyZXNzLWd1YXJk
LnRpbWVyIiA8PCdCNjRfVElNRVInCkBUSU1FUl9CNjRACkI2NF9USU1FUgpiYXNlNjQgLWQgPiIk
VE1QLzkwLWVncmVzcy1ndWFyZC5jb25mIiA8PCdCNjRfR0FURScKQEdBVEVfQjY0QApCNjRfR0FU
RQpbWyAkKHNoYTI1NnN1bSAiJFRNUC9yNS5zaCIgfCBjdXQgLWQnICcgLWYxKSA9PSAiJFI1X1NI
QSIgXV0gfHwgeyBlY2hvICdSNSBTSEEgbWlzbWF0Y2gnOyBleGl0IDE7IH0KYmFzaCAtbiAiJFRN
UC9yNS5zaCI7IGJhc2ggLW4gIiRUTVAvYWRkb24uc2giOyBweXRob24zICIkVE1QL2d1YXJkLnB5
IiBzZWxmLXRlc3QKIyBUaGlzIG1hcmtlciBhdXRob3JpemVzIHJlc3VtZSBvbmx5IGZvciB0aGUg
Vk0gd2hpY2ggdGhpcyBSNiBydW4gb3ducy4KTUFSSz0vdmFyL2xpYi9oeTItcjYvZGVwbG95Lmpz
b24KcHl0aG9uMyAtICIkSUQiICIkUFJPSkVDVCIgIiRaT05FIiAiJE5BTUUiICIkSVAiICIkTEFC
RUwiICIkUjVfU0hBIiAiJE1BUksiIDw8J1BZJwppbXBvcnQganNvbixvcyxwbGF0Zm9ybSxyZSxz
dGF0LHN1YnByb2Nlc3Msc3lzLHVybGxpYi5yZXF1ZXN0CmZyb20gcGF0aGxpYiBpbXBvcnQgUGF0
aApmcm9tIGRhdGV0aW1lIGltcG9ydCBkYXRldGltZSx0aW1lem9uZQpmcm9tIHpvbmVpbmZvIGlt
cG9ydCBab25lSW5mbwppZCxwcm9qZWN0LHpvbmUsbmFtZSxpcCxsYWJlbCxzaGEsbWFyaz1zeXMu
YXJndlsxOl0KZGVmIG1ldGEocGF0aCk6CiAgICBxPXVybGxpYi5yZXF1ZXN0LlJlcXVlc3QoJ2h0
dHA6Ly8xNjkuMjU0LjE2OS4yNTQvY29tcHV0ZU1ldGFkYXRhL3YxLycrcGF0aCxoZWFkZXJzPXsn
TWV0YWRhdGEtRmxhdm9yJzonR29vZ2xlJ30pCiAgICB3aXRoIHVybGxpYi5yZXF1ZXN0LmJ1aWxk
X29wZW5lcih1cmxsaWIucmVxdWVzdC5Qcm94eUhhbmRsZXIoe30pKS5vcGVuKHEsdGltZW91dD01
KSBhcyByOgogICAgICAgIGlmIHIuaGVhZGVycy5nZXQoJ01ldGFkYXRhLUZsYXZvcicpIT0nR29v
Z2xlJzogcmFpc2UgUnVudGltZUVycm9yKCdOb3QgR29vZ2xlIG1ldGFkYXRhJykKICAgICAgICBy
ZXR1cm4gci5yZWFkKCkuZGVjb2RlKCkuc3RyaXAoKQpkZWYgcmVxdWlyZShvayxtc2cpOgogICAg
aWYgbm90IG9rOiByYWlzZSBTeXN0ZW1FeGl0KCdTVE9QOiAnK21zZykKcmVxdWlyZSgobWV0YSgn
aW5zdGFuY2UvaWQnKSxtZXRhKCdwcm9qZWN0L3Byb2plY3QtaWQnKSxtZXRhKCdpbnN0YW5jZS96
b25lJykuc3BsaXQoJy8nKVstMV0sbWV0YSgnaW5zdGFuY2UvbmFtZScpLG1ldGEoJ2luc3RhbmNl
L25ldHdvcmstaW50ZXJmYWNlcy8wL2FjY2Vzcy1jb25maWdzLzAvZXh0ZXJuYWwtaXAnKSk9PShp
ZCxwcm9qZWN0LHpvbmUsbmFtZSxpcCksJ1RhcmdldCBtZXRhZGF0YSBtaXNtYXRjaCcpCm9zX3Jl
bGVhc2U9ZGljdCh4LnNwbGl0KCc9JywxKSBmb3IgeCBpbiBQYXRoKCcvZXRjL29zLXJlbGVhc2Un
KS5yZWFkX3RleHQoKS5zcGxpdGxpbmVzKCkgaWYgJz0nIGluIHgpCnJlcXVpcmUob3NfcmVsZWFz
ZS5nZXQoJ0lEJywnJykuc3RyaXAoJyInKT09J2RlYmlhbicgYW5kIG9zX3JlbGVhc2UuZ2V0KCdW
RVJTSU9OX0lEJywnJykuc3RyaXAoJyInKT09JzEzJyBhbmQgcGxhdGZvcm0ubWFjaGluZSgpPT0n
eDg2XzY0JywnT25seSBEZWJpYW4gMTMgYW1kNjQgc3VwcG9ydGVkJykKcD1QYXRoKG1hcmspOyBo
PVBhdGgoJy9ldGMvaHlzdGVyaWEvLmh5Mi1yNS1yZWFkeS5qc29uJykKaWYgcC5leGlzdHMoKSBv
ciBwLmlzX3N5bWxpbmsoKToKICAgIHJlcXVpcmUobm90IHAuaXNfc3ltbGluaygpIGFuZCBwLmlz
X2ZpbGUoKSBhbmQgcC5zdGF0KCkuc3RfdWlkPT0wIGFuZCBzdGF0LlNfSU1PREUocC5zdGF0KCku
c3RfbW9kZSk9PTBvNjAwLCdVbnNhZmUgUjYgbWFya2VyJykKICAgIHJlcXVpcmUoanNvbi5sb2Fk
cyhwLnJlYWRfdGV4dCgpKT09ZGljdChzY2hlbWE9MSxpZD1pZCxwcm9qZWN0PXByb2plY3Qsem9u
ZT16b25lLG5hbWU9bmFtZSxpcD1pcCxsYWJlbD1sYWJlbCxyNV9zaGEyNTY9c2hhKSwnUjYgcmVz
dW1lIGlkZW50aXR5IG9yIHZlcnNpb24gZGlmZmVyczsgbm8gY2hhbmdlcycpCiAgICBpZiBoLmV4
aXN0cygpOgogICAgICAgIHI9anNvbi5sb2FkcyhoLnJlYWRfdGV4dCgpKTsgcmVxdWlyZShyLmdl
dCgnaWQnKT09aWQgYW5kIHIuZ2V0KCdsYWJlbCcpPT1sYWJlbCwnRXhpc3RpbmcgUjUgbWFya2Vy
IG1pc21hdGNoJykKZWxzZToKICAgIHJlcXVpcmUobm90IGFueSh4LmV4aXN0cygpIG9yIHguaXNf
c3ltbGluaygpIGZvciB4IGluIChQYXRoKCcvdXNyL2xvY2FsL2Jpbi9oeXN0ZXJpYScpLFBhdGgo
Jy9ldGMvaHlzdGVyaWEnKSxQYXRoKCcvZXRjL2h5Mi1lZ3Jlc3MtZ3VhcmQnKSxQYXRoKCcvdXNy
L2xvY2FsL3NiaW4vaHkyLXRyYWZmaWMtcmVwb3J0LnB5JyksUGF0aCgnL3Vzci9sb2NhbC9zYmlu
L2h5Mi1kaXNrLWFsZXJ0LnB5JykpKSwnRXhpc3RpbmcgaW5zdGFsbGF0aW9uIGRldGVjdGVkLiBU
aGlzIHNjcmlwdCBvbmx5IGhhbmRsZXMgZnJlc2ggVk1zIG9yIGl0cyBvd24gaW50ZXJydXB0ZWQg
ZGVwbG95bWVudC4nKQogICAgcmVxdWlyZShzdWJwcm9jZXNzLnJ1bihbJ3N5c3RlbWN0bCcsJ2Nh
dCcsJ2h5c3RlcmlhLXNlcnZlci5zZXJ2aWNlJ10sc3Rkb3V0PXN1YnByb2Nlc3MuREVWTlVMTCxz
dGRlcnI9c3VicHJvY2Vzcy5ERVZOVUxMKS5yZXR1cm5jb2RlIT0wLCdFeGlzdGluZyBIWTIgc2Vy
dmljZScpCiAgICByZXF1aXJlKG5vdCBzdWJwcm9jZXNzLmNoZWNrX291dHB1dChbJ3NzJywnLUgn
LCctbHVuJywnc3BvcnQgPSA6NDQzJ10pLnN0cmlwKCksJ1VEUCA0NDMgYWxyZWFkeSBvY2N1cGll
ZCcpCmlmIG5vdCBQYXRoKCcvdmFyL2xpYi9oeTItZWdyZXNzLWd1YXJkL3N0YXRlLmpzb24nKS5l
eGlzdHMoKToKICAgIG5vdz1kYXRldGltZS5ub3codGltZXpvbmUudXRjKTsgYnRpbWU9aW50KG5l
eHQoeC5zcGxpdCgpWzFdIGZvciB4IGluIFBhdGgoJy9wcm9jL3N0YXQnKS5yZWFkX3RleHQoKS5z
cGxpdGxpbmVzKCkgaWYgeC5zdGFydHN3aXRoKCdidGltZSAnKSkpCiAgICBib290PWRhdGV0aW1l
LmZyb210aW1lc3RhbXAoYnRpbWUsdGltZXpvbmUudXRjKTsgcHQ9Wm9uZUluZm8oJ0FtZXJpY2Ev
TG9zX0FuZ2VsZXMnKQogICAgcmVxdWlyZShub3cuc3RyZnRpbWUoJyVZLSVtJyk9PW5vdy5hc3Rp
bWV6b25lKHB0KS5zdHJmdGltZSgnJVktJW0nKT09Ym9vdC5zdHJmdGltZSgnJVktJW0nKT09Ym9v
dC5hc3RpbWV6b25lKHB0KS5zdHJmdGltZSgnJVktJW0nKSwnRnJlc2ggcXVvdGEgYmFzZWxpbmUg
Y3Jvc3NlcyBVVEMvUGFjaWZpYyBtb250aGx5IGJvdW5kYXJ5OyBkbyBub3QgZ3Vlc3MgaW5pdGlh
bCB0cmFmZmljJykKcHJpbnQoJ1JFTU9URV9JREVOVElUWSBQQVNTJyxpZCx6b25lLG5hbWUsaXAp
ClBZClI1QVJHUz0oLS1tb2RlIGZyZXNoIC0tZXhwZWN0ZWQtaXAgIiRJUCIgLS1pbnN0YW5jZS1p
ZCAiJElEIiAtLWxhYmVsICIkTEFCRUwiKQpzdGFnZSByNV9wbGFuCmJhc2ggIiRUTVAvcjUuc2gi
ICIke1I1QVJHU1tAXX0iCmlmIFtbICRNT0RFID09IHBsYW4gXV07IHRoZW4gZWNobyAnUjZfUkVN
T1RFX1BMQU5fUEFTUyc7IGV4aXQgMDsgZmkKIyBBIHNlY29uZCBsaXZlIGlkZW50aXR5IGNoZWNr
IHdhcyBqdXN0IGNvbXBsZXRlZC4gT25seSBub3cgcGVyc2lzdCBvd25lcnNoaXAuCnByaXZhdGVf
ZGlyIC92YXIvbGliL2h5Mi1yNgpwcml2YXRlX2RpciAvdmFyL2xvZy9oeTItZGVwbG95L3I2CmV4
ZWMgOT4vdmFyL2xpYi9oeTItcjYvaW5zdGFsbC5sb2NrCmZsb2NrIC1uIDkgfHwgeyBlY2hvICdB
bm90aGVyIFI2IGluc3RhbGwgaXMgcnVubmluZyc7IGV4aXQgMTsgfQpSVU5MT0c9JChta3RlbXAg
L3Zhci9sb2cvaHkyLWRlcGxveS9yNi9ydW4tWFhYWFhYWFgubG9nKQpweXRob24zIC0gIiRNQVJL
IiAiJElEIiAiJFBST0pFQ1QiICIkWk9ORSIgIiROQU1FIiAiJElQIiAiJExBQkVMIiAiJFI1X1NI
QSIgPDwnUFknCmltcG9ydCBqc29uLG9zLHN5cwpmcm9tIHBhdGhsaWIgaW1wb3J0IFBhdGgKcD1Q
YXRoKHN5cy5hcmd2WzFdKTsgaWQscHJvamVjdCx6b25lLG5hbWUsaXAsbGFiZWwsc2hhPXN5cy5h
cmd2WzI6XQpzPWRpY3Qoc2NoZW1hPTEsaWQ9aWQscHJvamVjdD1wcm9qZWN0LHpvbmU9em9uZSxu
YW1lPW5hbWUsaXA9aXAsbGFiZWw9bGFiZWwscjVfc2hhMjU2PXNoYSkKaWYgcC5leGlzdHMoKToK
ICAgIGlmIGpzb24ubG9hZHMocC5yZWFkX3RleHQoKSkhPXM6IHJhaXNlIFN5c3RlbUV4aXQoJ1I2
IG1hcmtlciBtaXNtYXRjaCcpCmVsc2U6CiAgICBmZD1vcy5vcGVuKHAsb3MuT19XUk9OTFl8b3Mu
T19DUkVBVHxvcy5PX0VYQ0x8b3MuT19OT0ZPTExPVywwbzYwMCkKICAgIHdpdGggb3MuZmRvcGVu
KGZkLCd3JykgYXMgZjoganNvbi5kdW1wKHMsZik7IGYuZmx1c2goKTsgb3MuZnN5bmMoZi5maWxl
bm8oKSkKUFkKT1dORUQ9MQojIElmIGVhcmxpZXIgUjYgZmFpbGVkIGFmdGVyIHRoZSBSNSByZWFk
eSBtYXJrZXIsIGEgc3RvcHBlZCBzZXJ2aWNlIG1heSBiZSBzYWZlbHkKIyByZXN0YXJ0ZWQgb25s
eSBhZnRlciBjaGVja2luZyB0aGUgZXhhY3QgUjUgaGFzaGVzLiBOZXZlciByZXBsYWNlIGNyZWRl
bnRpYWxzLgppZiBbWyAtZiAvZXRjL2h5c3RlcmlhLy5oeTItcjUtcmVhZHkuanNvbiBdXSAmJiAh
IHN5c3RlbWN0bCBpcy1hY3RpdmUgLS1xdWlldCBoeXN0ZXJpYS1zZXJ2ZXIuc2VydmljZTsgdGhl
bgogIHN0YWdlIHJlc3VtZV9leGlzdGluZ19yNgogIHB5dGhvbjMgLSAiJElEIiAiJElQIiAiJExB
QkVMIiA8PCdQWScKaW1wb3J0IGpzb24saGFzaGxpYixzeXMKZnJvbSBwYXRobGliIGltcG9ydCBQ
YXRoCm09anNvbi5sb2FkcyhQYXRoKCcvZXRjL2h5c3RlcmlhLy5oeTItcjUtcmVhZHkuanNvbicp
LnJlYWRfdGV4dCgpKTsgaSxpcCxsYWJlbD1zeXMuYXJndlsxOl0KaWYgKG0uZ2V0KCdpZCcpLG0u
Z2V0KCdwdWJsaWNfaXAnKSxtLmdldCgnbGFiZWwnKSkhPShpLGlwLGxhYmVsKTogcmFpc2UgU3lz
dGVtRXhpdCgnUmVzdW1lIGlkZW50aXR5IG1pc21hdGNoJykKZm9yIGtleSxwYXRoIGluIFsoJ2Nv
bmZpZ19zaGEyNTYnLCcvZXRjL2h5c3RlcmlhL2NvbmZpZy55YW1sJyksKCdjZXJ0X3NoYTI1Nics
Jy9ldGMvaHlzdGVyaWEvc2VydmVyLmNydCcpXToKICAgIGlmIG0uZ2V0KGtleSkhPWhhc2hsaWIu
c2hhMjU2KFBhdGgocGF0aCkucmVhZF9ieXRlcygpKS5oZXhkaWdlc3QoKTogcmFpc2UgU3lzdGVt
RXhpdCgnUmVzdW1lIGhhc2ggbWlzbWF0Y2gnKQpQWQogIHN5c3RlbWN0bCBzdGFydCBoeXN0ZXJp
YS1zZXJ2ZXIuc2VydmljZQpmaQpzdGFnZSByNV9hcHBseQpiYXNoICIkVE1QL3I1LnNoIiAiJHtS
NUFSR1NbQF19IiAtLWNvbmZpcm0tY2xvdWQtaW5ncmVzcyAtLWFwcGx5CiMgUmVhZGJhY2s6IFI1
IGNvbXBsZXRpb24gbWFya2VyIGlzIHRoZSBnYXRlLCBub3QgbWVyZWx5IGEgcHJpbnRlZCBtZXNz
YWdlLgpweXRob24zIC0gIiRJRCIgIiRMQUJFTCIgPDwnUFknCmltcG9ydCBqc29uLHN5cwpmcm9t
IHBhdGhsaWIgaW1wb3J0IFBhdGgKZm9yIGYgaW4gKCcuaHkyLXI1LXJlYWR5Lmpzb24nLCcuaHky
LXI1LW1vbml0b3IuanNvbicpOgogICAgbT1qc29uLmxvYWRzKChQYXRoKCcvZXRjL2h5c3Rlcmlh
JykvZikucmVhZF90ZXh0KCkpCiAgICBpZiBtLmdldCgncHJvZmlsZScpIT0nZ2NwJyBvciBtLmdl
dCgnaWQnKSE9c3lzLmFyZ3ZbMV0gb3IgbS5nZXQoJ2xhYmVsJykhPXN5cy5hcmd2WzJdOiByYWlz
ZSBTeXN0ZW1FeGl0KCdSNSBjb21wbGV0aW9uIG1pc21hdGNoJykKUFkKc3RhZ2UgZGlza19hcHRf
YWRkb24KcHJpdmF0ZV9kaXIgL3Zhci9saWIvaHkyLWRpc2stYWxlcnQKYmFzaCAiJFRNUC9hZGRv
bi5zaCIKc3RhZ2UgZWdyZXNzX2d1YXJkCklGQUNFPSQocHl0aG9uMyAtYyAnaW1wb3J0IGpzb247
cHJpbnQoanNvbi5sb2FkKG9wZW4oIi9ldGMvaHlzdGVyaWEvLmh5Mi1yNS1yZWFkeS5qc29uIikp
WyJpZmFjZSJdKScpCltbICRJRkFDRSA9fiBeW0EtWmEtejAtOV8uLV17MSwxNX0kICYmICRJRkFD
RSAhPSBsbyAmJiAtciAvc3lzL2NsYXNzL25ldC8kSUZBQ0Uvc3RhdGlzdGljcy90eF9ieXRlcyBd
XSB8fCB7IGVjaG8gJ0ludmFsaWQgaW50ZXJmYWNlJzsgZXhpdCAxOyB9CnByaXZhdGVfZGlyIC9l
dGMvaHkyLWVncmVzcy1ndWFyZApwcml2YXRlX2RpciAvdmFyL2xpYi9oeTItZWdyZXNzLWd1YXJk
CnB5dGhvbjMgLSAiJElEIiAiJElGQUNFIiAiJExBQkVMIiAiJFRNUC9jb25maWcuanNvbiIgPDwn
UFknCmltcG9ydCBqc29uLHN5cwpmcm9tIHBhdGhsaWIgaW1wb3J0IFBhdGgKcD1QYXRoKHN5cy5h
cmd2WzRdKTsgcC53cml0ZV90ZXh0KGpzb24uZHVtcHMoZGljdChzY2hlbWE9MixpZD1zeXMuYXJn
dlsxXSxpZmFjZT1zeXMuYXJndlsyXSxsYWJlbD1zeXMuYXJndlszXSxsaW1pdD0xOTAwMDAwMDAw
MDApKSsnXG4nKTsgcC5jaG1vZCgwbzYwMCkKUFkKTkVXPTAKaWYgW1sgISAtZSAvZXRjL2h5Mi1l
Z3Jlc3MtZ3VhcmQvY29uZmlnLmpzb24gJiYgISAtTCAvZXRjL2h5Mi1lZ3Jlc3MtZ3VhcmQvY29u
ZmlnLmpzb24gXV07IHRoZW4KICBbWyAhIC1lIC92YXIvbGliL2h5Mi1lZ3Jlc3MtZ3VhcmQvc3Rh
dGUuanNvbiAmJiAhIC1MIC92YXIvbGliL2h5Mi1lZ3Jlc3MtZ3VhcmQvc3RhdGUuanNvbiBdXSB8
fCB7IGVjaG8gJ09ycGhhbiBndWFyZCBzdGF0ZTsgbm8gcmVzZXQnOyBleGl0IDE7IH0KICBORVc9
MQplbHNlCiAgW1sgLWYgL3Zhci9saWIvaHkyLWVncmVzcy1ndWFyZC9zdGF0ZS5qc29uICYmICEg
LUwgL3Zhci9saWIvaHkyLWVncmVzcy1ndWFyZC9zdGF0ZS5qc29uIF1dIHx8IHsgZWNobyAnR3Vh
cmQgc3RhdGUgbWlzc2luZzsgZG8gbm90IHJlc2V0JzsgZXhpdCAxOyB9CmZpCmluc3RhbGxfZXhh
Y3QgIiRUTVAvZ3VhcmQucHkiIC91c3IvbG9jYWwvc2Jpbi9oeTItZWdyZXNzLWd1YXJkLnB5IDA3
NTUKaW5zdGFsbF9leGFjdCAiJFRNUC9jb25maWcuanNvbiIgL2V0Yy9oeTItZWdyZXNzLWd1YXJk
L2NvbmZpZy5qc29uIDA2MDAKaWYgKCggTkVXICkpOyB0aGVuIHB5dGhvbjMgL3Vzci9sb2NhbC9z
YmluL2h5Mi1lZ3Jlc3MtZ3VhcmQucHkgaW5pdDsgZWxzZSBweXRob24zIC91c3IvbG9jYWwvc2Jp
bi9oeTItZWdyZXNzLWd1YXJkLnB5IHN0YXR1czsgZmkKaW5zdGFsbF9leGFjdCAiJFRNUC9oeTIt
ZWdyZXNzLWd1YXJkLnNlcnZpY2UiIC9ldGMvc3lzdGVtZC9zeXN0ZW0vaHkyLWVncmVzcy1ndWFy
ZC5zZXJ2aWNlIDA2NDQKaW5zdGFsbF9leGFjdCAiJFRNUC9oeTItZWdyZXNzLWd1YXJkLnRpbWVy
IiAvZXRjL3N5c3RlbWQvc3lzdGVtL2h5Mi1lZ3Jlc3MtZ3VhcmQudGltZXIgMDY0NApbWyAhIC1M
IC9ldGMvc3lzdGVtZC9zeXN0ZW0vaHlzdGVyaWEtc2VydmVyLnNlcnZpY2UuZCBdXSB8fCBleGl0
IDEKaW5zdGFsbCAtZCAtbSAwNzU1IC1vIHJvb3QgLWcgcm9vdCAvZXRjL3N5c3RlbWQvc3lzdGVt
L2h5c3RlcmlhLXNlcnZlci5zZXJ2aWNlLmQKaW5zdGFsbF9leGFjdCAiJFRNUC85MC1lZ3Jlc3Mt
Z3VhcmQuY29uZiIgL2V0Yy9zeXN0ZW1kL3N5c3RlbS9oeXN0ZXJpYS1zZXJ2ZXIuc2VydmljZS5k
LzkwLWVncmVzcy1ndWFyZC5jb25mIDA2NDQKc3lzdGVtZC1hbmFseXplIHZlcmlmeSAvZXRjL3N5
c3RlbWQvc3lzdGVtL2h5Mi1lZ3Jlc3MtZ3VhcmQuc2VydmljZSAvZXRjL3N5c3RlbWQvc3lzdGVt
L2h5Mi1lZ3Jlc3MtZ3VhcmQudGltZXIgaHlzdGVyaWEtc2VydmVyLnNlcnZpY2UKc3lzdGVtY3Rs
IGRhZW1vbi1yZWxvYWQKc3lzdGVtY3RsIGVuYWJsZSAtLW5vdyBoeTItZWdyZXNzLWd1YXJkLnRp
bWVyCnN5c3RlbWN0bCBzdGFydCBoeTItZWdyZXNzLWd1YXJkLnNlcnZpY2UKW1sgJChzeXN0ZW1j
dGwgc2hvdyAtcCBSZXN1bHQgLS12YWx1ZSBoeTItZWdyZXNzLWd1YXJkLnNlcnZpY2UpID09IHN1
Y2Nlc3MgXV0KZm9yIHMgaW4gaHlzdGVyaWEtc2VydmVyLnNlcnZpY2Ugdm5zdGF0LnNlcnZpY2Ug
aHkyLXRyYWZmaWMtbW9uaXRvci50aW1lciBoeTItZGlzay1hbGVydC50aW1lciBhcHQtY2FjaGUt
Y2xlYW4udGltZXIgaHkyLWVncmVzcy1ndWFyZC50aW1lcjsgZG8KICBzeXN0ZW1jdGwgaXMtYWN0
aXZlIC0tcXVpZXQgIiRzIjsgc3lzdGVtY3RsIGlzLWVuYWJsZWQgLS1xdWlldCAiJHMiCmRvbmUK
cHl0aG9uMyAvdXNyL2xvY2FsL3NiaW4vaHkyLWVncmVzcy1ndWFyZC5weSBzdGF0dXMKR1VBUkRF
RD0xCmVjaG8gJ0VHUkVTU19HVUFSRF9SRUFEWSAxOTAwMDAwMDAwMDAgYnl0ZXMnCnN0YWdlIHBy
aXZhdGVfY2xpZW50X2V4cG9ydApbWyAtbiAke1NVRE9fVVNFUjotfSAmJiAkU1VET19VU0VSICE9
IHJvb3QgXV0gfHwgeyBlY2hvICdSdW4gdmlhIHN1ZG8gZnJvbSB0aGUgU1NIIHVzZXInOyBleGl0
IDE7IH0KSE9NRV9VU0VSPSQoZ2V0ZW50IHBhc3N3ZCAiJFNVRE9fVVNFUiIgfCBjdXQgLWQ6IC1m
NikKW1sgLW4gJEhPTUVfVVNFUiAmJiAtZCAkSE9NRV9VU0VSIF1dClRBUkdFVD0iJEhPTUVfVVNF
Ui9oeTItcjYtY2xpZW50LSRJRC50YXIuZ3oiCiMgV3JpdGUgd2l0aCBTU0ggdXNlciBwcml2aWxl
Z2VzLCBuZXZlciBhcyByb290IGludG8gYSB1c2VyLWNvbnRyb2xsZWQgcGF0aC4KcnVudXNlciAt
dSAiJFNVRE9fVVNFUiIgLS0gc2ggLWMgJ3VtYXNrIDA3NzsgWyAhIC1MICIkMSIgXSB8fCBleGl0
IDE7IHQ9JChta3RlbXAgIiQxLnRtcC5YWFhYWFgiKSB8fCBleGl0IDE7IHRyYXAgInJtIC1mIC0t
IFwiJHRcIiIgRVhJVDsgY2F0ID4gIiR0IiAmJiBjaG1vZCA2MDAgIiR0IiAmJiBtdiAtZlQgIiR0
IiAiJDEiJyBzaCAiJFRBUkdFVCIgPC9yb290L2h5Mi1yNS1jbGllbnQtYnVuZGxlLnRhci5negpb
WyAkKHNoYTI1NnN1bSAiJFRBUkdFVCIgfCBjdXQgLWQnICcgLWYxKSA9PSAiJChzaGEyNTZzdW0g
L3Jvb3QvaHkyLXI1LWNsaWVudC1idW5kbGUudGFyLmd6IHwgY3V0IC1kJyAnIC1mMSkiIF1dCnBy
aW50ZiAnJXMgU0VSVkVSX1JFQURZIEdtYWlsX2V4dGVybmFsX3RpbWVyX3JlYm9vdF9OT1RfVkVS
SUZJRURcbicgIiQoZGF0ZSAtdSArJUZUJVRaKSIgPj4gIiRSVU5MT0ciCmVjaG8gIlI2X1NFUlZF
Ul9SRUFEWTsgZXh0ZXJuYWwgV2luZG93cy9HbWFpbCBkZWxpdmVyeS9uYXR1cmFsIHRpbWVyL3Jl
Ym9vdC9hY3R1YWwgc2h1dGRvd24gbm90IHZlcmlmaWVkOyBsb2c9JFJVTkxPRyIK
# PAYLOAD_WORKER_END
R6_EMBEDDED_PAYLOADS
