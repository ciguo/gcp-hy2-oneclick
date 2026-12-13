#!/usr/bin/env bash
# HY2 R5.0 release candidate | explicit fresh/repair | default read-only plan
set -eu
exec /usr/bin/python3 - "$@" <<'PY_R5_INSTALLER'
#!/usr/bin/env python3
"""HY2 R5 candidate, platform-specific wrapper generated from common reviewed core."""
import argparse, datetime as dt, fcntl, getpass, hashlib, ipaddress, json, os, re, shutil, socket, stat, subprocess, sys, tarfile, signal, tempfile, time, urllib.parse
from pathlib import Path
PROFILE = 'gcp'
VERSION = 'v2.14.0'
BIN = Path('/usr/local/bin/hysteria')
CFG = Path('/etc/hysteria/config.yaml')
SERVICE = 'hysteria-server.service'
MONITOR = Path('/usr/local/sbin/hy2-traffic-report.py')
MON_SERVICE = Path('/etc/systemd/system/hy2-traffic-monitor.service')
MON_TIMER = Path('/etc/systemd/system/hy2-traffic-monitor.timer')
TOKEN = Path('/etc/hy2-traffic-monitor/cloudflare_api_token')
STATE_DIR = Path('/var/lib/hy2-traffic-monitor')
MARKER = Path('/etc/hysteria/.hy2-r5-ready.json')
COMPLETE = Path('/etc/hysteria/.hy2-r5-monitor.json')
BASE_RULES = ['-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT','-A INPUT -p icmp -j ACCEPT','-A INPUT -i lo -j ACCEPT','-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT','-A INPUT -j REJECT --reject-with icmp-host-prohibited']
UDP_RULE = '-A INPUT -p udp -m udp --dport 443 -j ACCEPT'
OLD_ACL = ['reject(127.0.0.0/8)','reject(10.0.0.0/8)','reject(172.16.0.0/12)','reject(192.168.0.0/16)','reject(169.254.0.0/16)','reject(0.0.0.0/8)','reject(::1)','reject(fc00::/7)','reject(fe80::/10)','direct(all)']
ACL = OLD_ACL[:-1] + ['reject(localhost)','reject(metadata.google.internal)','direct(all)']
STATIC = {'type':'string','string':{'content':'Not Found','statusCode':404}}
LOG = None
STAGE = 'initial'

def fail(msg): raise RuntimeError(msg)
def record(event, detail=''):
    print(f'[{STAGE}] {event} {detail}', flush=True)
    if LOG:
        with (LOG/'events.jsonl').open('a',encoding='utf8') as f:
            f.write(json.dumps({'utc':dt.datetime.now(dt.timezone.utc).isoformat(),'stage':STAGE,'event':event,'detail':detail},ensure_ascii=False)+'\n')
def stage(name):
    global STAGE
    STAGE=name; record('START')
def cmd(*args, timeout=30, check=True, input=None):
    # Never log arguments/output by default: cert config and credentials are private.
    p=subprocess.run([str(a) for a in args],input=input,capture_output=True,text=True,timeout=timeout)
    if check and p.returncode: fail(f'{Path(str(args[0])).name} failed rc={p.returncode}; stage={STAGE}')
    return p
def out(*args,**kw): return cmd(*args,**kw).stdout.strip()
def active(s): return cmd('systemctl','is-active','--quiet',s,check=False).returncode==0
def enabled(s): return cmd('systemctl','is-enabled','--quiet',s,check=False).returncode==0
def regular(p): return p.is_file() and not p.is_symlink()
def private_dir(p, mode=0o700):
    if p.is_symlink(): fail(f'Unsafe symlink: {p}')
    p.mkdir(parents=True,exist_ok=True,mode=mode)
    s=p.stat()
    if not p.is_dir() or s.st_uid!=0 or stat.S_IMODE(s.st_mode)!=mode: fail(f'Unsafe directory owner/mode: {p}')
def atomic(p, data, mode=0o600, gid=0):
    if p.is_symlink() or (p.exists() and not regular(p)): fail(f'Unsafe file: {p}')
    if isinstance(data,str): data=data.encode()
    fd,tmp=tempfile.mkstemp(prefix='.'+p.name+'.',dir=p.parent)
    try:
        with os.fdopen(fd,'wb') as f:
            os.fchmod(f.fileno(),mode); os.fchown(f.fileno(),0,gid); f.write(data); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,p)
        dd=os.open(p.parent,os.O_DIRECTORY); os.fsync(dd); os.close(dd)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def sha(p): return hashlib.sha256(p.read_bytes()).hexdigest()
def jread(p):
    if not regular(p) or p.stat().st_uid!=0 or stat.S_IMODE(p.stat().st_mode)!=0o600: fail(f'Unsafe state file {p}')
    return json.loads(p.read_text())
def jwrite(p,d): atomic(p,json.dumps(d,ensure_ascii=False,indent=2)+'\n')
def meta(path):
    if PROFILE=='gcp': url='http://metadata.google.internal/computeMetadata/v1/'+path; header='Metadata-Flavor: Google'
    else: url='http://169.254.169.254/opc/v2/'+path; header='Authorization: Bearer Oracle'
    return out('curl','--noproxy','*','-fsS','--connect-timeout','2','--max-time','5','-H',header,url,timeout=7)
def identity(a):
    stage('identity')
    osr=dict(x.split('=',1) for x in Path('/etc/os-release').read_text().splitlines() if '=' in x and not x.startswith('#'))
    osid=osr.get('ID','').strip('"'); ver=osr.get('VERSION_ID','').strip('"'); arch=os.uname().machine
    if PROFILE=='oci':
        if (osid,ver,arch)!=('ubuntu','24.04','aarch64'): fail('OCI supported baseline: Ubuntu 24.04 ARM64 only')
        inst=json.loads(meta('instance/')); vnics=json.loads(meta('vnics/')); primary=[v for v in vnics if v.get('nicIndex')==0]
        if not primary and len(vnics)==1: primary=vnics
        if len(primary)!=1 or len(vnics)!=1: fail('OCI multi-VNIC unsupported')
        region=inst.get('canonicalRegionName') or (inst.get('regionInfo') or {}).get('regionIdentifier')
        if region!='ap-tokyo-1': fail('OCI supported region: ap-tokyo-1')
        ident={'id':inst['id'],'region':region,'private_ip':primary[0]['privateIp'],'public_ip':a.expected_ip,'name':inst.get('displayName','')}
        # OCI IMDS cannot independently verify public NAT IP.
    else:
        if (osid,ver) not in {('debian','13'),('debian','12'),('ubuntu','24.04'),('ubuntu','22.04')} or arch not in {'aarch64','x86_64'}: fail('GCP OS/arch not supported')
        nic=meta('instance/network-interfaces/').splitlines()
        if nic!=['0/']: fail('GCP multiple NICs or unsupported metadata directory listing')
        ident={'id':meta('instance/id'),'region':meta('instance/zone').split('/')[-1],'project':meta('project/project-id'),'name':meta('instance/name'),'private_ip':meta('instance/network-interfaces/0/ip'),'public_ip':meta('instance/network-interfaces/0/access-configs/0/external-ip')}
        if a.expected_ip and ident['public_ip']!=a.expected_ip: fail('GCP public IP mismatch')
    if a.instance_id and ident['id']!=a.instance_id: fail('Instance ID mismatch')
    if not ident['id'] or not re.fullmatch(r'[A-Za-z0-9_.-]+',ident['id']): fail('Missing/invalid instance ID')
    if ident['public_ip'] and not (ipaddress.ip_address(ident['public_ip']).version==4 and ipaddress.ip_address(ident['public_ip']).is_global): fail('Public address must be globally routable IPv4')
    routes=json.loads(out('ip','-j','-4','route','show','default')); devs={r.get('dev') for r in routes}
    if len(devs)!=1: fail('Default route ambiguous')
    dev=devs.pop()
    if not dev or not re.fullmatch(r'[A-Za-z0-9_.-]+',dev) or not Path('/sys/class/net',dev,'device').exists(): fail('No unique physical/default interface')
    ips=json.loads(out('ip','-j','-4','addr','show','dev',dev)); addrs={v['local'] for i in ips for v in i.get('addr_info',[])}
    if ident['private_ip'] not in addrs: fail('Default NIC does not match metadata private IP')
    ident.update(iface=dev,os=f'{osid} {ver}',arch=arch)
    if out('timedatectl','show','-p','Timezone','--value') not in {'UTC','Etc/UTC'}: fail('UTC required for report date boundaries; timezone will not be modified')
    if not active('ssh.service'): fail('SSH service not active; do not change server')
    record('IDENTITY',json.dumps(ident,ensure_ascii=False))
    return ident

def apt(*packages):
    stage('dependencies'); record('INSTALL',' '.join(packages))
    cmd('apt-get','update',timeout=300)
    plan=out('apt-get','-s','install','--no-install-recommends',*packages,timeout=60)
    if re.search(r'^Remv ',plan,re.M) or re.search(r'^Inst \S+ \[',plan,re.M):fail('Dependency transaction would remove or upgrade installed packages; stop')
    cmd('apt-get','install','-y','--no-install-recommends','--no-remove','--no-upgrade',*packages,timeout=600)

def input_variant(rules):
    return rules in [BASE_RULES,BASE_RULES[:-1]+[UDP_RULE,BASE_RULES[-1]],[UDP_RULE]+BASE_RULES]
def persisted_patch(data):
    text=data.decode(); lines=text.splitlines(keepends=True)
    if not any(x.startswith(':INPUT ACCEPT ') for x in lines): fail('Unexpected persistent INPUT policy')
    rules=[x.rstrip('\r\n') for x in lines if x.startswith('-A INPUT ')]
    if not input_variant(rules): fail('Unrecognized OCI persistent INPUT rules')
    if UDP_RULE in rules: return data
    idx=next(i for i,x in enumerate(lines) if x.rstrip('\r\n')==BASE_RULES[-1]); lines.insert(idx,UDP_RULE+'\n'); return ''.join(lines).encode()
def firewall_prepare():
    stage('host_firewall')
    # No GCP host or cloud rule writes. Fresh GCP requires simple open INPUT.
    if shutil.which('ufw') and 'Status: active' in out('ufw','status'): fail('Active UFW; review manually')
    if shutil.which('nft'):
        chains=[x['chain'] for x in json.loads(out('nft','-j','list','ruleset'))['nftables'] if 'chain' in x and x['chain'].get('hook')=='input']
        if any((c.get('family'),c.get('table'),c.get('name')) not in {('ip','filter','INPUT'),('ip6','filter','INPUT')} for c in chains): fail('Unexpected independently managed INPUT chain')
    if PROFILE=='gcp':
        if shutil.which('iptables') and out('iptables','-S','INPUT')!='-P INPUT ACCEPT': fail('Nontrivial GCP host INPUT; review UDP443 manually, no rule change')
        return None
    p=Path('/etc/iptables/rules.v4')
    if not regular(p) or not enabled('netfilter-persistent.service'): fail('OCI persistent firewall unavailable; no writes')
    runtime=out('iptables','-S','INPUT').splitlines()
    if not runtime or runtime[0]!='-P INPUT ACCEPT' or not input_variant(runtime[1:]): fail('Unrecognized OCI runtime INPUT rules')
    old=p.read_bytes(); new=persisted_patch(old); st=p.stat(); mode=stat.S_IMODE(st.st_mode)
    cmd('iptables-restore','--test',input=new.decode())
    atomic(LOG/'rules.v4.before',old)
    record('BACKUP',str(LOG/'rules.v4.before'))
    return {'p':p,'old':old,'new':new,'mode':mode,'gid':st.st_gid,'runtime_added':False,'file_changed':False,'runtime_original':runtime}
def firewall_apply(f):
    if f is None:return
    p=f['p']
    if p.read_bytes()!=f['old'] or out('iptables','-S','INPUT').splitlines()!=f['runtime_original']: fail('Firewall changed concurrently')
    if f['new']!=f['old']: atomic(p,f['new'],f['mode'],f['gid']); f['file_changed']=True
    if UDP_RULE not in f['runtime_original']:
        cmd('iptables','-w','5','-I','INPUT','5','-p','udp','--dport','443','-j','ACCEPT'); f['runtime_added']=True
    cmd('iptables','-C','INPUT','-p','udp','--dport','443','-j','ACCEPT')
    if p.read_bytes()!=f['new']: fail('Persistent firewall readback mismatch')
    record('PASS','OCI UDP443 only; remaining file bytes preserved')
def firewall_rollback(f):
    if not f:return
    try:
        if f['runtime_added']:
            expected=f['runtime_original'][:-1]+[UDP_RULE,f['runtime_original'][-1]]
            if out('iptables','-S','INPUT').splitlines()!=expected: fail('Runtime firewall changed concurrently; review manually')
            cmd('iptables','-w','5','-D','INPUT','-p','udp','--dport','443','-j','ACCEPT')
        if f['file_changed']:
            if f['p'].read_bytes()!=f['new']: fail('Persistent firewall changed concurrently; review manually')
            atomic(f['p'],f['old'],f['mode'],f['gid'])
        record('ROLLBACK_PASS','owned UDP rule only')
    except Exception as e: record('ROLLBACK_FAILED',str(e))

def load_yaml(path):
    import yaml
    class UniqueLoader(yaml.SafeLoader): pass
    def mapping(loader,node,deep=False):
        pairs=loader.construct_pairs(node,deep=deep); d={}
        for k,v in pairs:
            if k in d: fail('Duplicate YAML mapping key')
            d[k]=v
        return d
    UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,mapping)
    return yaml.load(path.read_text(),Loader=UniqueLoader)
def dump_yaml(obj):
    import yaml
    return yaml.safe_dump(obj,sort_keys=False,allow_unicode=True)
def repair_config(obj):
    allowed={'listen','tls','auth','congestion','masquerade','acl','quic','bandwidth','ignoreClientBandwidth','disableUDP'}
    if not isinstance(obj,dict) or set(obj)-allowed: fail('Unknown/custom HY2 config; no blind ACL or routing change')
    if obj.get('listen') not in {'0.0.0.0:443',':443'}: fail('Only existing UDP443 supported; preserve other configurations manually')
    if not isinstance(obj.get('tls'),dict) or set(obj['tls'])-{'cert','key','sniGuard'} or obj['tls'].get('cert')!='/etc/hysteria/server.crt' or obj['tls'].get('key')!='/etc/hysteria/server.key': fail('Unrecognized TLS config, not overwriting')
    auth=obj.get('auth')
    if not isinstance(auth,dict) or set(auth)!={'type','password'} or auth.get('type')!='password' or not isinstance(auth.get('password'),str) or not auth['password']: fail('Only simple existing password auth supported')
    acl=obj.get('acl')
    if acl is not None and acl not in ({'inline':OLD_ACL},{'inline':ACL}): fail('Custom ACL: preserve and review manually')
    masq=obj.get('masquerade')
    if masq is not None and (not isinstance(masq,dict) or masq.get('type') not in {'proxy','string'} or set(masq)-{'type','proxy','string'}): fail('Custom masquerade: preserve and review manually')
    if masq and masq.get('type')=='string' and masq!=STATIC: fail('Custom static response: review before replacing')
    if masq and masq.get('type')=='proxy' and 'proxy' not in masq: fail('Malformed proxy masquerade')
    result=dict(obj); result['masquerade']=STATIC; result['acl']={'inline':ACL}
    return result

def service_group():
    import pwd
    if not BIN.is_file() or BIN.is_symlink(): fail('Official binary missing/unexpected symlink')
    v=out(BIN,'version');
    if not re.search(r'(?<![\d.])v?2\.14\.0(?![\d.])',v): fail('Unsupported HY2 version; no automatic upgrade')
    u=out('systemctl','show','-p','User','--value',SERVICE)
    if u!='hysteria' or out('systemctl','show','-p','Group','--value',SERVICE) not in {'','hysteria'} or out('systemctl','show','-p','NoNewPrivileges','--value',SERVICE)!='yes': fail('Unexpected HY2 service user or hardening; review manually')
    execstart=out('systemctl','show','-p','ExecStart','--value',SERVICE)
    if '/usr/local/bin/hysteria' not in execstart or '/etc/hysteria/config.yaml' not in execstart: fail('Unknown service command/config path')
    gid=pwd.getpwnam(u).pw_gid
    if gid==0: fail('Service has root primary group')
    return gid

def tls_identity(cert,key,public):
    for p in (cert,key):
        if not regular(p) or p.stat().st_uid!=0: fail('Missing or unsafe cert/key owner/type')
    pub1=out('openssl','x509','-in',cert,'-pubkey','-noout'); pub2=out('openssl','pkey','-in',key,'-pubout')
    if pub1!=pub2: fail('TLS cert and key do not match')
    san=out('openssl','x509','-in',cert,'-noout','-ext','subjectAltName')
    names=re.findall(r'DNS:([^,\s]+)',san); ips=re.findall(r'IP Address:([^,\s]+)',san)
    candidates=[(n,'-verify_hostname') for n in names if re.fullmatch(r'[A-Za-z0-9.-]+',n) and '*' not in n]
    if public in ips: candidates.append((public,'-verify_ip'))
    for name,flag in candidates:
        if cmd('openssl','verify','-CAfile',cert,flag,name,cert,check=False).returncode==0: return name
    fail('Certificate SAN/trust mismatch, expired, or public IP changed; do not rotate automatically')

def acl_test(path, ident):
    stage('acl_test')
    tests=[('tcp','169.254.169.254:80','reject'),('tcp','127.0.0.1:22','reject'),('udp',ident['private_ip']+':111','reject'),('tcp','[::1]:22','reject'),('tcp','[fd20:ce::254]:80','reject'),('tcp','1.1.1.1:443','direct'),('udp','1.1.1.1:443','direct')]
    if PROFILE=='gcp': tests.append(('tcp','metadata.google.internal:80','reject'))
    for proto,dst,expected in tests:
        p=cmd('runuser','-u','hysteria','--',BIN,'acl','test','-c',path,'--proto',proto,dst,timeout=15,check=False)
        combined=p.stdout+'\n'+p.stderr
        if p.returncode or not re.search(r'^\s*Outbound:\s*'+expected+r'(?:\s|$)',combined,re.I|re.M):
            # Save only sanitized Outbound/Rule diagnostic, not raw config or auth.
            detail='; '.join(line.strip()[:200] for line in combined.splitlines() if re.match(r'^\s*(Outbound|Rule):',line))
            fail(f'ACL test {proto} {dst} failed rc={p.returncode}; {detail}')
        record('PASS',f'{proto} {dst} -> {expected}')

def listener_ok():
    pid=out('systemctl','show','-p','MainPID','--value',SERVICE)
    return active(SERVICE) and pid.isdigit() and int(pid)>0 and f'pid={pid},' in out('ss','-H','-lunp','sport = :443')
def local_test(obj,name,cert):
    stage('local_tls_auth_https')
    with tempfile.TemporaryDirectory(prefix='hy2-r5-test-') as td:
        with socket.socket() as s:s.bind(('127.0.0.1',0)); port=s.getsockname()[1]
        conf=Path(td)/'client.yaml'; conf.write_text(dump_yaml({'server':'127.0.0.1:443','auth':obj['auth']['password'],'tls':{'sni':name,'insecure':False,'ca':str(cert)},'socks5':{'listen':f'127.0.0.1:{port}'}})); conf.chmod(0o600)
        with (Path(td)/'client.log').open('wb') as log:
            p=subprocess.Popen([str(BIN),'client','-c',str(conf)],stdout=log,stderr=log)
            try:
                for _ in range(60):
                    if p.poll() is not None: fail('Local authenticated TLS client exited')
                    try:
                        with socket.create_connection(('127.0.0.1',port),timeout=.2): break
                    except OSError: time.sleep(.25)
                else: fail('Local SOCKS listener unavailable')
                for url in ('https://www.google.com/generate_204','https://www.cloudflare.com/'):
                    r=cmd('curl','--noproxy','','--proxy',f'socks5h://127.0.0.1:{port}','--connect-timeout','8','--max-time','15','-sS','-o','/dev/null','-w','%{http_code}',url,timeout=18,check=False)
                    if p.poll() is None and r.returncode==0 and r.stdout.strip().isdigit() and 200<=int(r.stdout.strip())<400: record('PASS','Local verified TLS + authenticated HY2 HTTPS'); return
                fail('Local HY2 HTTPS test failed (no external client claim)')
            finally:
                if p.poll() is None:
                    p.terminate()
                    try:p.wait(timeout=4)
                    except subprocess.TimeoutExpired:p.kill();p.wait()

def bundle(obj,name,cert,ident,label):
    stage('client_bundle')
    # A URI cannot carry the complete PEM for every client. Verification stays enabled: insecure=0.
    auth=obj['auth']['password']; query=urllib.parse.urlencode({'sni':name,'insecure':'0'})
    uri=f'hysteria2://{urllib.parse.quote(auth,safe="")}@{ident["public_ip"]}:443/?{query}#{urllib.parse.quote(label,safe="")}\n'
    target=Path('/root/hy2-r5-client-bundle.tar.gz'); textfile=Path('/root/hy2-r5-client.txt')
    with tempfile.TemporaryDirectory(prefix='hy2-r5-bundle-') as td:
        d=Path(td); (d/'node-uri.txt').write_text(uri); shutil.copyfile(cert,d/'server.crt')
        (d/'client.yaml').write_text(dump_yaml({'server':ident['public_ip']+':443','auth':auth,'tls':{'sni':name,'insecure':False,'ca':'server.crt'},'socks5':{'listen':'127.0.0.1:1080'}}))
        (d/'README.txt').write_text('Private bundle: URI and YAML contain password. Do not upload publicly. v2rayN: sing-box, import URI, paste full server.crt PEM into fixed certificate, set SNI to '+name+', AllowInsecure OFF; test actual browsing. URI alone does not carry PEM. Existing certificate is retained in repair mode.\n')
        for file in d.iterdir(): file.chmod(0o600)
        with tarfile.open(d/'bundle.tar.gz','w:gz') as t:
            for fn in ('node-uri.txt','server.crt','client.yaml','README.txt'): t.add(d/fn,arcname=fn)
        atomic(target,(d/'bundle.tar.gz').read_bytes()); atomic(textfile,uri)
    record('PASS','Private client bundle /root/hy2-r5-client-bundle.tar.gz (no key/token)')

def secure_files(gid):
    # Never touch OCI network, SSH, or other service files.
    if CFG.parent.is_symlink() or CFG.parent.stat().st_uid!=0: fail('Unsafe HY2 directory')
    os.chown(CFG.parent,0,gid); os.chmod(CFG.parent,0o750)
    for p in (CFG,Path('/etc/hysteria/server.crt'),Path('/etc/hysteria/server.key')):
        if not regular(p) or p.stat().st_uid!=0: fail(f'Unsafe file owner/type: {p}')
        os.chown(p,0,gid); os.chmod(p,0o640)
    for p in (CFG,Path('/etc/hysteria/server.crt'),Path('/etc/hysteria/server.key')):
        cmd('runuser','-u','hysteria','--','test','-r',p)
    for p in CFG.parent.glob('config.yaml.pre-unified.*'):
        if regular(p) and p.stat().st_uid==0: os.chmod(p,0o600)

def prepare_existing(ident,label):
    stage('existing_hy2')
    if CFG.parent.is_symlink() or not regular(CFG) or CFG.stat().st_uid!=0 or not listener_ok() or not enabled(SERVICE): fail('Existing service/UDP443 unhealthy or not enabled; no blind repair')
    gid=service_group(); old=CFG.read_bytes(); obj=load_yaml(CFG); newobj=repair_config(obj)
    cert=Path(obj['tls']['cert']); key=Path(obj['tls']['key']); name=tls_identity(cert,key,ident['public_ip'])
    local_test(obj,name,cert) # prove original local service before restart
    atomic(LOG/'config.before.yaml',old)
    secure_files(gid)
    if newobj!=obj:
        # Config file readable by non-root service user; YAML suffix required.
        fd,t=tempfile.mkstemp(prefix='.r5-',suffix='.yaml',dir=CFG.parent); os.close(fd); temp=Path(t)
        changed=False
        try:
            atomic(temp,dump_yaml(newobj),0o640,gid); acl_test(temp,ident)
            if CFG.read_bytes()!=old: fail('Config changed concurrently')
            os.replace(temp,CFG); changed=True
            stage('repair_restart'); cmd('systemctl','restart',SERVICE,timeout=60)
            if not listener_ok(): fail('HY2 listener after repair missing')
            local_test(newobj,name,cert)
        except BaseException:
            if changed:
                try:
                    atomic(CFG,old,0o640,gid); cmd('systemctl','restart',SERVICE,timeout=60)
                    if not listener_ok():fail('Original listener not restored')
                    record('ROLLBACK_PASS','Original config restored; certificate/password unchanged')
                except Exception as e:record('ROLLBACK_FAILED',str(e))
            raise
        finally:
            if temp.exists(): temp.unlink()
    else: acl_test(CFG,ident); record('NO_CHANGE','Security config already matches; no restart')
    bundle(newobj,name,cert,ident,label)
    return newobj

def fresh(ident,label):
    stage('fresh_preflight')
    if any(p.exists() or p.is_symlink() for p in (BIN,CFG,Path('/etc/hysteria/server.crt'),Path('/etc/hysteria/server.key'))) or cmd('systemctl','cat',SERVICE,check=False).returncode==0: fail('Existing HY2 files/service; choose repair after review')
    if out('ss','-H','-lun','sport = :443'): fail('UDP443 occupied')
    fw=firewall_prepare(); installed=False; started=False
    try:
        firewall_apply(fw)
        stage('official_install')
        with tempfile.TemporaryDirectory(prefix='hy2-r5-official-') as td:
            script=Path(td)/'install.sh'
            cmd('curl','-fsSL','--connect-timeout','10','--max-time','90','https://get.hy2.sh/','-o',script,timeout=100)
            record('INSTALLER_SHA256',sha(script))
            cmd('env','HYSTERIA_USER=hysteria','bash',script,'--version',VERSION,timeout=300); installed=True
        gid=service_group(); cmd('systemctl','stop',SERVICE,timeout=60)
        if not regular(CFG):fail('Missing official sample config')
        atomic(LOG/'official-sample.yaml',CFG.read_bytes())
        if CFG.parent.is_symlink():fail('Unsafe HY2 directory')
        os.chown(CFG.parent,0,gid); os.chmod(CFG.parent,0o750)
        cert=Path('/etc/hysteria/server.crt'); key=Path('/etc/hysteria/server.key')
        if cert.exists() or key.exists() or cert.is_symlink() or key.is_symlink():fail('Unexpected certificate files')
        name='hy2.invalid' # local certificate identity only; no DNS lookup or public domain required
        with tempfile.TemporaryDirectory(prefix='hy2-r5-cert-') as td:
            c,k=Path(td)/'cert.pem',Path(td)/'key.pem'
            cmd('openssl','req','-x509','-newkey','rsa:2048','-sha256','-days','3650','-nodes','-keyout',k,'-out',c,'-subj','/CN='+name,'-addext','subjectAltName=DNS:'+name+',IP:'+ident['public_ip'],timeout=60)
            atomic(cert,c.read_bytes(),0o640,gid); atomic(key,k.read_bytes(),0o640,gid)
        import secrets
        obj={'listen':'0.0.0.0:443','tls':{'cert':str(cert),'key':str(key)},'auth':{'type':'password','password':secrets.token_hex(32)},'congestion':{'type':'bbr','bbrProfile':'standard'},'masquerade':STATIC,'acl':{'inline':ACL}}
        atomic(CFG,dump_yaml(obj),0o640,gid); secure_files(gid)
        if tls_identity(cert,key,ident['public_ip'])!=name:fail('Unexpected new certificate identity')
        acl_test(CFG,ident); stage('fresh_start'); cmd('systemctl','enable','--now',SERVICE,timeout=60); started=True
        if not listener_ok() or not enabled(SERVICE): fail('Fresh service/UDP443 not ready')
        local_test(obj,name,cert); bundle(obj,name,cert,ident,label)
        return obj
    except BaseException:
        # Leave official binaries and credentials for diagnosis; do not delete package/system assets.
        if installed or cmd('systemctl','cat',SERVICE,check=False).returncode==0:
            p=cmd('systemctl','disable','--now',SERVICE,timeout=60,check=False)
            if p.returncode or active(SERVICE): record('ROLLBACK_FAILED','Cannot confirm fresh service stopped; retain firewall and files'); raise
            record('ROLLBACK_PASS','Fresh service stopped; files retained for diagnosis, no blind retry')
        firewall_rollback(fw); raise

MONITOR_TEMPLATE = '#!/usr/bin/env python3\nimport calendar\nimport fcntl\nimport json\nimport logging\nimport os\nimport shutil\nimport socket\nimport stat\nimport subprocess\nimport sys\nimport tempfile\nfrom datetime import date, datetime, time, timezone\nfrom logging.handlers import RotatingFileHandler\nfrom pathlib import Path\nfrom urllib.error import HTTPError, URLError\nfrom urllib.request import Request, urlopen\n\nACCOUNT_ID = __ACCOUNT_ID__\nSENDER = __SENDER__\nRECIPIENT = __RECIPIENT__\nINTERFACE = __INTERFACE__\nNODE_LABEL = __LABEL__\nQUOTA_GB = __QUOTA__\nTOKEN_FILE = Path("/etc/hy2-traffic-monitor/cloudflare_api_token")\nSTATE_DIR = Path("/var/lib/hy2-traffic-monitor")\nSTATE_FILE = STATE_DIR / "state.json"\nLOG_FILE = Path("/var/log/hy2-traffic-monitor.log")\nLOCK_FILE = Path("/run/lock/hy2-traffic-monitor.lock")\nAPI_URL = f"https://api.cloudflare.com/client/v4/accounts/{ACCOUNT_ID}/email/sending/send"\nTHRESHOLDS_GB = __THRESHOLDS__\n\nlogger = logging.getLogger("hy2-traffic-monitor")\n\n\ndef setup_logging():\n    logger.setLevel(logging.INFO)\n    fmt = logging.Formatter("%(asctime)s UTC %(levelname)s %(message)s")\n    import time as clock\n    fmt.converter = clock.gmtime\n    fh = RotatingFileHandler(LOG_FILE, maxBytes=1048576, backupCount=4, encoding="utf-8")\n    fh.setFormatter(fmt)\n    sh = logging.StreamHandler(sys.stdout)\n    sh.setFormatter(fmt)\n    logger.addHandler(fh)\n    logger.addHandler(sh)\n\n\ndef atomic_save(state):\n    STATE_DIR.mkdir(parents=True, exist_ok=True)\n    fd, tmp = tempfile.mkstemp(prefix=".state-", dir=STATE_DIR)\n    try:\n        with os.fdopen(fd, "w", encoding="utf-8") as f:\n            json.dump(state, f, ensure_ascii=False, indent=2)\n            f.write("\\n")\n            f.flush()\n            os.fsync(f.fileno())\n        os.chmod(tmp, 0o600)\n        os.replace(tmp, STATE_FILE)\n    except Exception:\n        try:\n            os.unlink(tmp)\n        except FileNotFoundError:\n            pass\n        raise\n\n\ndef load_state():\n    if STATE_FILE.is_symlink():\n        raise RuntimeError("状态文件不得为符号链接")\n    if STATE_FILE.exists():\n        st = STATE_FILE.stat()\n        if st.st_uid != 0 or stat.S_IMODE(st.st_mode) & 0o077:\n            raise RuntimeError("状态文件权限异常，拒绝读取/覆盖")\n        with STATE_FILE.open(encoding="utf-8") as f:\n            state = json.load(f)\n        if state.get("schema") != 1:\n            raise RuntimeError("状态文件版本不兼容，拒绝覆盖")\n        state.setdefault("thresholds_sent", {})\n        state.setdefault("periods_sent", [])\n        state.setdefault("monthly_sent", [])\n        return state\n\n    state = {\n        "schema": 1,\n        "installed_at": datetime.now(timezone.utc).date().isoformat(),\n        "thresholds_sent": {},\n        "periods_sent": [],\n        "monthly_sent": []\n    }\n    atomic_save(state)\n    logger.info("初始化状态文件；基准日期=%s", state["installed_at"])\n    return state\n\n\ndef parse_date(obj, include_day=True):\n    if not isinstance(obj, dict):\n        return None\n    try:\n        day = obj.get("day", 1) if include_day else 1\n        return date(int(obj["year"]), int(obj["month"]), int(day))\n    except (KeyError, TypeError, ValueError):\n        return None\n\n\ndef vnstat_json(mode, limit):\n    binary = shutil.which("vnstat")\n    if not binary:\n        raise RuntimeError("找不到现有 vnStat；不会自动安装")\n    cp = subprocess.run(\n        [binary, "--json", mode, str(limit), "-i", INTERFACE],\n        check=True, capture_output=True, text=True, timeout=30\n    )\n    doc = json.loads(cp.stdout)\n    iface = next(\n        (x for x in doc.get("interfaces", []) if x.get("name") == INTERFACE),\n        None\n    )\n    if iface is None:\n        raise RuntimeError(f"vnStat 中找不到网卡 {INTERFACE}")\n    if str(doc.get("jsonversion")) != "2":\n        raise RuntimeError("不支持的 vnStat JSON 版本，拒绝误读单位")\n    updated = (iface.get("updated") or {}).get("timestamp")\n    if updated is None or not -120 <= datetime.now(timezone.utc).timestamp() - int(updated) <= 1200:\n        raise RuntimeError("vnStat 数据未更新或时间异常，拒绝发送过期报告")\n    return iface\n\n\ndef load_data():\n    mi = vnstat_json("m", 25)\n    di = vnstat_json("d", 62)\n    created = parse_date((mi.get("created") or {}).get("date") or {})\n    months = {}\n    days = {}\n    for row in (mi.get("traffic") or {}).get("month", []):\n        d = parse_date(row.get("date") or {}, False)\n        if d:\n            months[d] = row\n    for row in (di.get("traffic") or {}).get("day", []):\n        d = parse_date(row.get("date") or {})\n        if d:\n            days[d] = row\n    for collection in (months, days):\n        for row in collection.values():\n            if any(type(row.get(k)) is not int or row[k] < 0 for k in (\'rx\',\'tx\')):\n                raise RuntimeError("vnStat RX/TX 记录缺失或非有效字节数")\n    if not months:\n        raise RuntimeError("vnStat 没有可读取的月度数据")\n    return months, days, created\n\n\ndef read_token():\n    if TOKEN_FILE.is_symlink():\n        raise RuntimeError("Token 不得为符号链接")\n    st = TOKEN_FILE.stat()\n    if st.st_uid != 0 or stat.S_IMODE(st.st_mode) != 0o600:\n        raise RuntimeError("Token 必须为 root 所有且权限为 600")\n    token = TOKEN_FILE.read_text(encoding="utf-8").strip()\n    if not token:\n        raise RuntimeError("Token 文件为空")\n    return token\n\n\ndef send_email(subject, body):\n    payload = {\n        "from": SENDER,\n        "to": RECIPIENT,\n        "subject": subject,\n        "text": body\n    }\n    req = Request(\n        API_URL,\n        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),\n        headers={\n            "Authorization": f"Bearer {read_token()}",\n            "Content-Type": "application/json"\n        },\n        method="POST"\n    )\n    try:\n        with urlopen(req, timeout=30) as response:\n            raw = response.read().decode("utf-8", errors="replace")\n    except HTTPError as exc:\n        raise RuntimeError(f"Cloudflare HTTP {exc.code}") from None\n    except URLError as exc:\n        raise RuntimeError("Cloudflare 网络错误；发送结果可能未知，检查 API 日志") from None\n\n    result = json.loads(raw)\n    if result.get("success") is not True:\n        raise RuntimeError(\n            "Cloudflare API 失败：" +\n            str([e.get("code") for e in result.get("errors", []) if isinstance(e, dict)])\n        )\n    info = result.get("result") or {}\n    delivered = info.get("delivered") or []\n    queued = info.get("queued") or []\n    if RECIPIENT not in delivered and RECIPIENT not in queued:\n        raise RuntimeError(\n            "API 成功但收件人未进入 delivered/queued"\n        )\n    logger.info(\n        "邮件 API 已接受；delivered=%s queued=%s message_id=%s",\n        RECIPIENT in delivered, RECIPIENT in queued,\n        info.get("message_id", "unknown")\n    )\n    return info.get("message_id", "unknown")\n\n\ndef resource_snapshot():\n    try:\n        import time as clock\n        def cpu_counts():\n            v = [int(x) for x in Path("/proc/stat").read_text().splitlines()[0].split()[1:9]]\n            return sum(v), v[3] + v[4]\n        a, ai = cpu_counts()\n        clock.sleep(0.5)\n        b, bi = cpu_counts()\n        cpu = 100 * (1 - (bi-ai)/(b-a)) if b > a else 0\n        m = {}\n        for line in Path("/proc/meminfo").read_text().splitlines():\n            key, val = line.split(":", 1)\n            if key in ("MemTotal", "MemAvailable"):\n                m[key] = int(val.split()[0])\n        mem = 100 * (1 - m["MemAvailable"]/m["MemTotal"])\n        disk = shutil.disk_usage("/")\n        disk_pct = 100 * disk.used / (disk.used + disk.free)\n        return ["资源快照（发送时点，非周期均值）：",\n                f"CPU {cpu:.1f}%；内存 {mem:.1f}%；根分区 {disk_pct:.1f}%",\n                f"根分区：总 {disk.total/1024**3:.2f} GiB，已用 {disk.used/1024**3:.2f} GiB，可用 {disk.free/1024**3:.2f} GiB"]\n    except Exception as exc:\n        logger.warning("资源快照读取失败：%s", type(exc).__name__)\n        return ["资源快照：读取失败，不影响流量统计。"]\n\n\ndef send_report(subject, body):\n    disclaimer = "\\n".join([\n        "节点：" + NODE_LABEL,\n        __DISCLAIMER__,\n        "首次统计月从 vnStat 建库开始，建库之前及当天早期的流量不可恢复；关机、采集故障或计数器重置也可能造成漏计。",\n        *resource_snapshot(),\n    ])\n    return send_email(NODE_LABEL + "｜" + subject, body + "\\n\\n" + disclaimer)\n\n\ndef fmt_bytes(value):\n    return (\n        f"{value / 1_000_000_000:.3f} GB（十进制） / "\n        f"{value / 1_000_000_000_000:.6f} TB / "\n        f"{value / (1024 ** 3):.3f} GiB"\n    )\n\n\ndef month_start(d):\n    return date(d.year, d.month, 1)\n\n\ndef next_month(d):\n    if d.month == 12:\n        return date(d.year + 1, 1, 1)\n    return date(d.year, d.month + 1, 1)\n\n\ndef month_key(d):\n    return f"{d.year:04d}-{d.month:02d}"\n\n\ndef current_month_tx(months, today):\n    row = months.get(month_start(today))\n    if row is None or "tx" not in row:\n        raise RuntimeError(f"vnStat 缺少当前月份 {month_key(today)} 的 TX")\n    return int(row["tx"])\n\n\ndef check_thresholds(state, months, today, created):\n    tx = current_month_tx(months, today)\n    key = month_key(today)\n    sent = set(int(x) for x in state["thresholds_sent"].get(key, []))\n    crossed = [\n        threshold for threshold in THRESHOLDS_GB\n        if tx >= threshold * 1_000_000_000 and threshold not in sent\n    ]\n    if not crossed:\n        logger.info("阈值检查：本月 TX=%s；无新阈值触发", fmt_bytes(tx))\n        return\n\n    body = "\\n".join([\n        "HY2 月度出站流量阈值告警",\n        f"实例：{socket.gethostname()}",\n        f"网卡：{INTERFACE}",\n        "统计来源：现有 vnStat 数据库，只读",\n        "统计日期口径：UTC",\n        f"统计月份：{key}",\n        f"数据库创建日期：{created or \'未知\'}",\n        f"当前累计 TX：{fmt_bytes(tx)}",\n        "本次新触发阈值：" + "、".join(f"{x} GB" for x in crossed),\n        "阈值单位：十进制 GB（1 GB = 1,000,000,000 bytes）",\n        f"检查时间 UTC：{datetime.now(timezone.utc).isoformat()}"\n    ])\n    send_report(\n        f"HY2 出站流量告警｜{key}｜{\',\'.join(map(str, crossed))} GB",\n        body\n    )\n    state["thresholds_sent"][key] = sorted(sent.union(crossed))\n    atomic_save(state)\n    logger.warning("阈值告警已发送：%s GB", crossed)\n\n\ndef report_periods(state, days, created, now):\n    sent = set(state["periods_sent"])\n    install_date = date.fromisoformat(state["installed_at"])\n    today = now.date()\n    cursor = month_start(install_date)\n    last_month = month_start(today)\n\n    while cursor <= last_month:\n        last_day = calendar.monthrange(cursor.year, cursor.month)[1]\n        periods = [\n            (date(cursor.year, cursor.month, 1), date(cursor.year, cursor.month, 10)),\n            (date(cursor.year, cursor.month, 11), date(cursor.year, cursor.month, 20)),\n            (date(cursor.year, cursor.month, 21), date(cursor.year, cursor.month, last_day))\n        ]\n\n        for start, end in periods:\n            if end < install_date:\n                continue\n            # vnStat stores UTC calendar days; never send an unfinished day.\n            due = end < today and (today.toordinal() > end.toordinal()+1 or\n                                  now.time().replace(tzinfo=None) >= time(1, 0))\n            key = f"{start.isoformat()}_{end.isoformat()}"\n            if not due or key in sent:\n                continue\n\n            db_start = created or (min(days) if days else None)\n            if db_start is None:\n                logger.warning("报告 %s 无法确定数据库起始日期，暂不发送", key)\n                continue\n            coverage_start = max(start, db_start)\n            coverage_end = min(end, today)\n            if coverage_start > coverage_end:\n                continue\n\n            rows = [\n                (d, int(row.get("tx", 0)))\n                for d, row in sorted(days.items())\n                if coverage_start <= d <= coverage_end\n            ]\n            if not rows:\n                logger.warning("报告 %s 无有效日记录，暂不发送", key)\n                continue\n            total = sum(value for _, value in rows)\n            rx_total = sum(int(days[d]["rx"]) for d, _ in rows)\n            expected = (coverage_end - coverage_start).days + 1\n            lines = [\n                "HY2 十日流量报告",\n                f"实例：{socket.gethostname()}",\n                f"网卡：{INTERFACE}",\n                "数据来源：现有 vnStat 数据库，只读",\n                "统计日期口径：UTC",\n                f"报告区间：{start} 至 {end}",\n                f"数据库创建日期：{created or \'未知\'}",\n                f"可用覆盖区间：{coverage_start} 至 {coverage_end}",\n                f"有记录日数：{len(rows)} / {expected}",\n                f"有记录日 TX 合计：{fmt_bytes(total)}",\n                f"有记录日 RX 合计：{fmt_bytes(rx_total)}",\n                "每日 TX（bytes）："\n            ]\n            lines.extend(f"  {d.isoformat()}  {value}" for d, value in rows)\n            if coverage_start > start:\n                lines.append(\n                    f"数据限制：{start} 至 "\n                    f"{date.fromordinal(coverage_start.toordinal()-1)} "\n                    "早于数据库创建时间，无法回补。"\n                )\n            if len(rows) != expected:\n                lines.append(\n                    "数据限制：存在未记录日期；未记录日期没有按零流量计算。"\n                )\n            lines.append(\n                f"生成时间 UTC：{datetime.now(timezone.utc).isoformat()}"\n            )\n            send_report(\n                f"HY2 十日流量报告｜{start} 至 {end}",\n                "\\n".join(lines)\n            )\n            state["periods_sent"].append(key)\n            atomic_save(state)\n            sent.add(key)\n            logger.info("十日报告发送成功：%s", key)\n\n        cursor = next_month(cursor)\n\n\ndef report_monthly(state, months, created, now):\n    today = now.date()\n    install_date = date.fromisoformat(state["installed_at"])\n    cursor = month_start(install_date)\n    sent = set(state["monthly_sent"])\n\n    while cursor < month_start(today):\n        key = month_key(cursor)\n        if key not in sent:\n            following = next_month(cursor)\n            if today == following and now.time().replace(tzinfo=None) < time(1, 0):\n                break\n            row = months.get(cursor)\n            if row is None:\n                logger.warning("月报 %s 暂无 vnStat 月度记录，等待重试", key)\n            else:\n                last_day = calendar.monthrange(cursor.year, cursor.month)[1]\n                coverage_start = cursor\n                if created and created.year == cursor.year and created.month == cursor.month:\n                    coverage_start = max(cursor, created)\n                tx = int(row.get("tx", 0))\n                lines = [\n                    "HY2 月度流量汇总",\n                    f"实例：{socket.gethostname()}",\n                    f"网卡：{INTERFACE}",\n                    "数据来源：现有 vnStat 数据库，只读",\n                    "统计日期口径：UTC",\n                    f"统计月份：{key}",\n                    f"数据库创建日期：{created or \'未知\'}",\n                    f"数据覆盖起始日：{coverage_start}",\n                    f"月度 TX 出站合计：{fmt_bytes(tx)}",\n                    f"月度 RX 入站合计：{fmt_bytes(int(row[\'rx\']))}"\n                ]\n                if coverage_start > cursor:\n                    lines.append(\n                        f"数据限制：非完整自然月；{cursor} 至 "\n                        f"{date.fromordinal(coverage_start.toordinal()-1)} "\n                        "没有数据库历史。"\n                    )\n                lines.extend([\n                    f"月度结束日：{date(cursor.year, cursor.month, last_day)}",\n                    f"生成时间 UTC：{datetime.now(timezone.utc).isoformat()}"\n                ])\n                send_report(f"HY2 月度流量汇总｜{key}", "\\n".join(lines))\n                state["monthly_sent"].append(key)\n                atomic_save(state)\n                sent.add(key)\n                logger.info("月度报告发送成功：%s", key)\n        cursor = next_month(cursor)\n\n\ndef send_test(months, days, today, created):\n    tx = current_month_tx(months, today)\n    today_tx = int(days.get(today, {}).get("tx", 0))\n    body = "\\n".join([\n        "HY2 流量报告系统正式链路测试。",\n        f"实例：{socket.gethostname()}",\n        f"网卡：{INTERFACE}",\n        f"当前月份：{month_key(today)}",\n        f"数据库创建日期：{created or \'未知\'}",\n        f"本月累计 TX：{fmt_bytes(tx)}",\n        f"本月累计 RX：{fmt_bytes(int(months[month_start(today)][\'rx\']))}",\n        f"今日 TX：{fmt_bytes(today_tx)}",\n        "数据来源：现有 vnStat 数据库，只读。",\n        "统计日期口径：UTC。",\n        "由正式报告程序通过 Cloudflare REST API 发送。",\n        f"测试时间 UTC：{datetime.now(timezone.utc).isoformat()}"\n    ])\n    send_report(\n        f"HY2 Traffic Monitor｜正式报告链路测试｜{socket.gethostname()}",\n        body\n    )\n\n\ndef main():\n    if os.geteuid() != 0:\n        raise RuntimeError("必须以 root 身份运行")\n    if len(sys.argv) != 2 or sys.argv[1] not in {"run", "test"}:\n        raise RuntimeError("用法：hy2-traffic-report.py {run|test}")\n\n    if subprocess.check_output(["timedatectl", "show", "-p", "Timezone", "--value"], text=True).strip() not in {"UTC", "Etc/UTC"}:\n        raise RuntimeError("系统时区非 UTC，停止以避免错误统计；不会修改时区")\n    setup_logging()\n    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)\n    with LOCK_FILE.open("w") as lock:\n        fcntl.flock(lock, fcntl.LOCK_EX)\n        state = load_state()\n        now = datetime.now(timezone.utc)\n        today = now.date()\n        months, days, created = load_data()\n\n        if sys.argv[1] == "test":\n            send_test(months, days, today, created)\n        else:\n            check_thresholds(state, months, today, created)\n            report_periods(state, days, created, now)\n            report_monthly(state, months, created, now)\n\n        logger.info("执行完成：mode=%s", sys.argv[1])\n\n\nif __name__ == "__main__":\n    try:\n        main()\n    except Exception as exc:\n        if not logger.handlers:\n            setup_logging()\n        logger.error("执行失败：%s: %s", type(exc).__name__, str(exc) if isinstance(exc, RuntimeError) else "检查本机配置及系统日志")\n        sys.exit(1)\n'
MAIL_DEFAULTS = ('', '', '')
MON_SERVICE_TEXT = '''[Unit]
Description=HY2 Traffic Monitor and Email Reports
Wants=network-online.target vnstat.service
After=network-online.target vnstat.service
[Service]
Type=oneshot
User=root
Group=root
UMask=0077
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/bin/python3 /usr/local/sbin/hy2-traffic-report.py run
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
TimeoutStartSec=300
'''
MON_TIMER_TEXT = '''[Unit]
Description=Hourly HY2 Traffic Monitoring Schedule
[Timer]
OnCalendar=*-*-* *:00:00 UTC
Persistent=true
AccuracySec=1min
Unit=hy2-traffic-monitor.service
[Install]
WantedBy=timers.target
'''

def monitor_render(ident,label):
    quota,thresholds=(10000,(6000,8000,9000)) if PROFILE=='oci' else (200,(100,150,180))
    disclaimer=('10 TB 为 OCI 账号级公网出站免费额度参考；需核对账单及其他实例。' if PROFILE=='oci' else '200 GB 为 GCP Standard Tier 月度参考，可能跨项目共享；必须核对网络层级、SKU、区域和账单，不是每台实例独享额度。')+' 本机网卡 TX 含非计费流量，不能替代云账单；告警不是硬性费用上限。'
    values={'ACCOUNT_ID':MAIL_DEFAULTS[0],'SENDER':MAIL_DEFAULTS[1],'RECIPIENT':MAIL_DEFAULTS[2],'INTERFACE':ident['iface'],'LABEL':label,'QUOTA':quota,'THRESHOLDS':thresholds,'DISCLAIMER':disclaimer}
    text=MONITOR_TEMPLATE
    for k,v in values.items(): text=text.replace('__'+k+'__',repr(v))
    compile(text,'hy2-traffic-report.py','exec')
    return {MONITOR:(text,0o755),MON_SERVICE:(MON_SERVICE_TEXT,0o644),MON_TIMER:(MON_TIMER_TEXT,0o644)}

def monitor_preflight(ident,label):
    files=monitor_render(ident,label)
    for p,(text,mode) in files.items():
        if p.exists() or p.is_symlink():
            if not regular(p) or p.stat().st_uid!=0 or p.read_bytes()!=text.encode() or stat.S_IMODE(p.stat().st_mode)!=mode: fail(f'Existing non-R5 monitor file: {p}. Preserve existing version; review migration separately.')
    for p in (TOKEN.parent,STATE_DIR):
        if p.exists() or p.is_symlink():
            if p.is_symlink() or not p.is_dir() or p.stat().st_uid!=0 or stat.S_IMODE(p.stat().st_mode)!=0o700: fail(f'Unexpected monitor directory: {p}')
    if TOKEN.exists() or TOKEN.is_symlink(): check_token(TOKEN)
    state=STATE_DIR/'state.json'
    if state.exists() or state.is_symlink():
        data=jread(state)
        if data.get('schema')!=1: fail('Unknown existing monitor state schema')
    return files

def check_token(p):
    if not regular(p) or p.stat().st_uid!=0 or stat.S_IMODE(p.stat().st_mode)!=0o600: fail('Token must be a regular root-owned 0600 file')
    s=p.read_text().strip()
    if not s or any(c.isspace() for c in s): fail('Token empty/invalid')
    return s

def provision_token(a):
    if TOKEN.exists():check_token(TOKEN); return
    if a.token_file: secret=check_token(Path(a.token_file))
    else:
        # Never fall back to echoing input if no real terminal is available.
        try:
            with open('/dev/tty','w') as tty:
                if not os.isatty(tty.fileno()):fail('No terminal for hidden token input')
                import warnings
                with warnings.catch_warnings():
                    warnings.simplefilter('error', getpass.GetPassWarning)
                    secret=getpass.getpass('Paste existing Cloudflare Email Sending API Token (hidden): ',stream=tty).strip()
        except (OSError,EOFError):fail('No TTY: provision root-owned 0600 token file, then rerun with --token-file')
    if not secret or any(c.isspace() for c in secret):fail('Invalid token')
    atomic(TOKEN,secret+'\n'); del secret

def vnstat_sample(iface):
    p=cmd('vnstat','--json','m','25','-i',iface,check=False,timeout=30)
    if p.returncode:return False
    try:
        doc=json.loads(p.stdout); i=next(x for x in doc['interfaces'] if x['name']==iface); now=dt.datetime.now(dt.timezone.utc)
        return str(doc['jsonversion'])=='2' and -120<=now.timestamp()-int(i['updated']['timestamp'])<=1200 and any(r['date']['year']==now.year and r['date']['month']==now.month and isinstance(r.get('tx'),int) and isinstance(r.get('rx'),int) for r in i['traffic']['month'])
    except (KeyError,ValueError,TypeError,StopIteration):return False

def monitor_install(a,ident,label,files):
    stage('vnstat')
    if not shutil.which('vnstat'):apt('vnstat')
    cmd('systemctl','enable','--now','vnstat.service',timeout=60)
    # --dbiflist 1 is machine-readable, whitespace-separated interface names.
    listed=out('vnstat','--dbiflist','1').split()
    if ident['iface'] not in listed:
        cmd('vnstat','--add','-i',ident['iface'],check=False)
        if ident['iface'] not in out('vnstat','--dbiflist','1').split():fail('vnStat interface not registered')
    for n in range(61):
        if vnstat_sample(ident['iface']):break
        if n%6==0:record('WAIT','vnStat initial data update; no database reset'); cmd('curl','-4','--noproxy','*','-fsS','--max-time','5','-o','/dev/null','https://www.google.com/generate_204',timeout=7,check=False)
        if n<60:time.sleep(10)
    else:fail('vnStat has no fresh current-month data; HY2 retained; rerun')
    if not active('vnstat.service') or not enabled('vnstat.service'):fail('vnStat service not active/enabled')
    record('PASS','Existing/default NIC vnStat JSON v2 has fresh current-month counters')
    stage('monitor_files')
    private_dir(TOKEN.parent); private_dir(STATE_DIR); provision_token(a)
    # Recheck all destinations immediately before writing.
    monitor_preflight(ident,label)
    for p,(text,mode) in files.items():
        if not p.exists(): atomic(p,text,mode)
        if p.read_bytes()!=text.encode():fail('Monitor persistence readback mismatch')
    cmd('systemd-analyze','verify',MON_SERVICE,MON_TIMER,timeout=60)
    cmd('systemctl','daemon-reload',timeout=60)
    stage('monitor_email')
    testmark=STATE_DIR/'r5-test-accepted.json'
    testbinding={'id':ident['id'],'profile':PROFILE,'program_sha256':sha(MONITOR)}
    if testmark.exists() or testmark.is_symlink():
        if jread(testmark)!=testbinding:fail('Existing test receipt differs; review manually')
        record('NO_CHANGE','Previous test API accepted; not resending automatically')
    else:
        p=cmd('/usr/bin/python3',MONITOR,'test',timeout=120,check=False)
        if p.returncode:fail('Official report program email test failed; inspect /var/log/hy2-traffic-monitor.log, preserve HY2 and vnStat')
        jwrite(testmark,testbinding); record('PASS','Cloudflare accepted test email; Gmail delivery not yet verified')
    stage('monitor_timer')
    cmd('systemctl','enable','--now','hy2-traffic-monitor.timer',timeout=60)
    cmd('systemctl','start','hy2-traffic-monitor.service',timeout=320)
    if out('systemctl','show','-p','Result','--value','hy2-traffic-monitor.service')!='success':fail('Scheduled program manual invocation failed')
    if not active('hy2-traffic-monitor.timer') or not enabled('hy2-traffic-monitor.timer'):fail('Monitor timer not active/enabled')
    if not listener_ok() or not active('ssh.service'):fail('HY2/SSH final state verification failed')
    check_ssh()
    if not enabled(SERVICE):fail('HY2 service not enabled; review manually')
    record('PASS','Timer active/enabled and service manual run successful; automatic timer fire pending')
    jwrite(COMPLETE,{'id':ident['id'],'profile':PROFILE,'label':label,'iface':ident['iface'],'config_sha256':sha(CFG),'monitor_sha256':sha(MONITOR),'email':'API_ACCEPTED_NOT_GMAIL_VERIFIED','external_client':'NOT_TESTED','timer_natural_fire':'NOT_TESTED','reboot':'NOT_TESTED'})

def check_ssh():
    stage('ssh_guard')
    if not active('ssh.service'):fail('SSH inactive')
    # Report effective security only. No sshd_config/key/port changes.
    p=cmd('sshd','-T',check=False)
    if p.returncode:fail('sshd effective configuration cannot be read')
    lines=[x for x in p.stdout.splitlines() if x.split(' ',1)[0] in {'port','permitrootlogin','pubkeyauthentication','passwordauthentication'}]
    record('READ_ONLY','; '.join(lines))
    if 'pubkeyauthentication yes' not in lines:fail('Existing SSH public-key auth disabled; review manually')

def main():
    global LOG
    parser=argparse.ArgumentParser(description=f'HY2 R5 {PROFILE.upper()} integrated candidate (plan by default; no cloud API writes)')
    parser.add_argument('--mode',choices=('fresh','repair'),required=False)
    parser.add_argument('--expected-ip'); parser.add_argument('--instance-id'); parser.add_argument('--label')
    parser.add_argument('--apply',action='store_true'); parser.add_argument('--confirm-cloud-ingress',action='store_true',help='Administrator verified UDP443 cloud ingress on target VM; no cloud firewall writes')
    parser.add_argument('--token-file',help='Optional existing root-owned 0600 token file on TARGET host (not token value)')
    parser.add_argument('--logs',action='store_true',help='Show path of latest R5 run')
    a=parser.parse_args()
    if a.apply and not all(MAIL_DEFAULTS):fail('Public edition: use controller with your own Cloudflare mail settings')
    if os.geteuid()!=0:fail('Use sudo; no root SSH login required')
    if a.logs:
        base=Path('/var/log/hy2-deploy/r5')
        if not base.is_dir(): print('No R5 logs');return
        paths=sorted(p for p in base.iterdir() if p.is_dir() and not p.is_symlink())
        print(paths[-1] if paths else 'No R5 logs');return
    if a.apply and (not a.mode or not a.expected_ip or not a.instance_id or not a.confirm_cloud_ingress):fail('Apply requires --mode, --expected-ip, --instance-id and --confirm-cloud-ingress; run read-only plan first')
    ident=identity(a); check_ssh()
    label=a.label or f'{PROFILE}-{ident["id"].split(".")[-1][-20:]}'
    if not re.fullmatch(r'[A-Za-z0-9_.-]{1,48}',label):fail('Invalid node label')
    existing=regular(CFG) or BIN.exists() or cmd('systemctl','cat',SERVICE,check=False).returncode==0
    stage('plan')
    record('MODE',a.mode or ('repair suggested' if existing else 'fresh suggested'))
    record('LABEL',label)
    record('PROTECTION','No SSH/network/VNIC/cloud changes; OCI fresh only may add one UDP443 host rule')
    if not a.apply:
        blockers=[]
        if a.mode=='fresh' and existing and not MARKER.is_file(): blockers.append('Existing HY2; use repair')
        if a.mode=='repair' and not existing: blockers.append('No HY2; use fresh')
        if existing:
            record('READ_ONLY',f'HY2 active={active(SERVICE)}, enabled={enabled(SERVICE)}')
            try:
                service_group()
                record('PASS','Known version, service identity and config path')
                if regular(CFG) and cmd('/usr/bin/python3','-c','import yaml',check=False).returncode==0:
                    o=load_yaml(CFG); n=repair_config(o); record('READ_ONLY','HY2 security update needed='+str(o!=n))
                    if ident['public_ip']:
                        name=tls_identity(Path(o['tls']['cert']),Path(o['tls']['key']),ident['public_ip']); record('TLS_SAN',name)
                else: record('DEFERRED','PyYAML missing or config absent: apply rechecks before writes')
            except Exception as exc: blockers.append(str(exc) if type(exc) is RuntimeError else type(exc).__name__)
        try: monitor_preflight(ident,label); record('PASS','No conflicting monitor destination files')
        except Exception as exc: blockers.append(str(exc) if type(exc) is RuntimeError else type(exc).__name__)
        for problem in blockers: record('BLOCKER',problem)
        record('PLAN_ONLY','No package/config/service writes. Copy exact instance id from IDENTITY for apply. Cloud ingress and OCI public IP require console verification.')
        if blockers: fail('Read-only plan has blockers; do not apply')
        return
    base=Path('/var/log/hy2-deploy/r5'); private_dir(base)
    # One lock shared by both platform entry scripts on the same machine.
    lockdir=Path('/run/hy2-r5'); private_dir(lockdir)
    with (lockdir/'install.lock').open('a') as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:fail('Another R5 installer is active')
        LOG=Path(tempfile.mkdtemp(prefix=dt.datetime.now(dt.timezone.utc).strftime('%Y%m%dT%H%M%SZ-'),dir=base))
        record('BEGIN',f'profile={PROFILE} mode={a.mode} label={label}')
        try:
            stage('monitor_preflight'); files=monitor_preflight(ident,label)
            if a.token_file:check_token(Path(a.token_file))
            if not TOKEN.exists() and not a.token_file:
                # Fail before touching HY2 when credentials cannot be supplied securely.
                try:
                    with open('/dev/tty','w') as tty:
                        if not os.isatty(tty.fileno()):fail('No TTY for token input')
                except OSError:fail('No TTY and no root-owned token file; no changes')
            if MARKER.exists() or MARKER.is_symlink():
                m=jread(MARKER)
                if any(m.get(k)!=v for k,v in {'id':ident['id'],'profile':PROFILE,'label':label,'public_ip':ident['public_ip'],'iface':ident['iface'],'config_sha256':sha(CFG),'cert_sha256':sha(Path('/etc/hysteria/server.crt'))}.items()):fail('Existing R5 marker or server identity changed; no automatic resume')
                if not listener_ok() or not enabled(SERVICE):fail('Previously ready HY2 unhealthy; no blind reinstall')
                record('RESUME','Retain HY2 config, cert and password; monitor stage only')
                if COMPLETE.exists() or COMPLETE.is_symlink():
                    c=jread(COMPLETE)
                    if not all(regular(x) for x in (MONITOR,MON_SERVICE,MON_TIMER,TOKEN,Path('/root/hy2-r5-client-bundle.tar.gz'))) or c.get('id')!=ident['id'] or c.get('config_sha256')!=sha(CFG) or c.get('monitor_sha256')!=sha(MONITOR) or not all(active(x) for x in ('vnstat.service','hy2-traffic-monitor.timer')) or not enabled('hy2-traffic-monitor.timer') or not vnstat_sample(ident['iface']):fail('Completed R5 state unhealthy or changed; inspect, do not recreate')
                    record('NO_CHANGE','Already complete; no extra email or reinstall');jwrite(LOG/'result.json',{'status':'NO_CHANGE','external_client':'NOT_TESTED'}); return
            else:
                if a.mode=='fresh' and existing:fail('Existing HY2 detected; use explicit repair, not fresh')
                if a.mode=='repair' and not existing:fail('No existing HY2; use explicit fresh')
                # Only install PyYAML if absent, and never update a running HY2 binary.
                if cmd('/usr/bin/python3','-c','import yaml',check=False).returncode:apt('python3-yaml')
                if a.mode=='fresh':fresh(ident,label)
                else:prepare_existing(ident,label)
                if not listener_ok() or not enabled(SERVICE):fail('HY2 gate incomplete (active listener + enabled required)')
                jwrite(MARKER,{'id':ident['id'],'profile':PROFILE,'label':label,'public_ip':ident['public_ip'],'iface':ident['iface'],'config_sha256':sha(CFG),'cert_sha256':sha(Path('/etc/hysteria/server.crt'))})
                record('PASS','HY2 ready marker saved before monitor stage')
            monitor_install(a,ident,label,files)
            jwrite(LOG/'result.json',{'status':'SERVER_MONITOR_READY','gmail_delivery':'NOT_VERIFIED','external_client':'NOT_TESTED','timer_natural_fire':'NOT_TESTED','reboot':'NOT_TESTED'})
            record('SERVER_MONITOR_READY','Confirm Gmail, external client, natural timer fire separately; no automatic reboot')
        except BaseException as exc:
            # YAML exceptions may include secrets in source snippets. Do not persist their text.
            msg=str(exc) if type(exc) is RuntimeError else type(exc).__name__
            record('FAILED',msg)
            jwrite(LOG/'result.json',{'status':'FAILED','stage':STAGE,'reason':msg,'hy2_marker_present':MARKER.is_file()})
            raise
        finally:print('Run log:',LOG,flush=True)

if __name__=='__main__':
    os.umask(0o077)
    os.environ['DEBIAN_FRONTEND']='noninteractive'
    os.environ['NEEDRESTART_MODE']='l'
    def interrupted(signum,frame): raise RuntimeError('Interrupted by signal '+str(signum))
    for sig in (signal.SIGHUP,signal.SIGTERM): signal.signal(sig,interrupted)
    try: main()
    except (Exception,KeyboardInterrupt) as exc:
        print('STOP:',str(exc) if type(exc) is RuntimeError else type(exc).__name__,file=sys.stderr);sys.exit(1)

PY_R5_INSTALLER
