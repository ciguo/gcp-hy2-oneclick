#!/usr/bin/python3
"""R6 guard: conservative local TX counters, UTC + Pacific monthly windows."""
import argparse, fcntl, json, os, re, stat, subprocess, sys, tempfile, time, runpy
from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo
LIMIT=190_000_000_000
PT=ZoneInfo('America/Los_Angeles')
CONFIG=Path('/etc/hy2-egress-guard/config.json')
STATE=Path('/var/lib/hy2-egress-guard/state.json')
LOCK=STATE.parent/'guard.lock'

def require(ok,msg):
    if not ok: raise RuntimeError(msg)
def private_json(p):
    require(not p.is_symlink() and p.is_file(),f'Missing/unsafe {p}')
    st=p.stat(); require(st.st_uid==0 and stat.S_IMODE(st.st_mode)==0o600,f'Unsafe permissions {p}')
    return json.loads(p.read_text())
def save(p,s):
    require(not p.is_symlink(),f'Unsafe state {p}')
    fd,tmp=tempfile.mkstemp(dir=p.parent,prefix='.state-')
    try:
        with os.fdopen(fd,'w') as f:
            json.dump(s,f,ensure_ascii=False); f.write('\n'); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,p)
        d=os.open(p.parent,os.O_DIRECTORY)
        try: os.fsync(d)
        finally: os.close(d)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def months(now): return {'utc':now.astimezone(timezone.utc).strftime('%Y-%m'),'pacific':now.astimezone(PT).strftime('%Y-%m')}
def advance(old,keys,boot,raw,seed=0):
    if old is None: return {k:{'month':m,'tx':max(raw,seed)} for k,m in keys.items()}
    delta=raw-old['raw'] if old['boot']==boot and raw>=old['raw'] else raw
    result={}
    for k,m in keys.items():
        prior=old['windows'][k]; require(m>=prior['month'],'Clock went backward across month; refusing to reset')
        n=prior['tx']+delta if m==prior['month'] else delta
        if k=='utc': n=max(n,seed)
        result[k]={'month':m,'tx':n}
    return result

def validate(s,c):
    require(s.get('schema')==2 and s.get('id')==c['id'] and s.get('iface')==c['iface'],'Guard state binding mismatch')
    require(type(s.get('raw')) is int and s['raw']>=0 and isinstance(s.get('boot'),str),'Invalid counter state')
    require(set(s.get('windows',{}))=={'utc','pacific'},'Invalid window state')
    for w in s['windows'].values():
        require(re.fullmatch(r'\d{4}-(0[1-9]|1[0-2])',w.get('month','')) and type(w.get('tx')) is int and w['tx']>=0,'Invalid monthly total')
    require(isinstance(s.get('notified'),list) and all(isinstance(x,str) for x in s['notified']),'Invalid notification state')

def sample(c,now):
    i=c['iface']; require(re.fullmatch(r'[A-Za-z0-9_.-]{1,15}',i) and i!='lo','Invalid NIC')
    raw=int(Path('/sys/class/net',i,'statistics/tx_bytes').read_text()); require(raw>=0,'Invalid live TX')
    boot=Path('/proc/sys/kernel/random/boot_id').read_text().strip()
    return raw,boot

def vnseed(c,now):
    j=json.loads(subprocess.check_output(['vnstat','--json','m','25','-i',c['iface']],timeout=5))
    require(str(j.get('jsonversion'))=='2','Unexpected vnStat JSON version')
    iface=next(x for x in j['interfaces'] if x['name']==c['iface'])
    require(-120<=now.timestamp()-int(iface['updated']['timestamp'])<=1200,'Stale vnStat data')
    row=next((x for x in iface['traffic']['month'] if x['date']['year']==now.year and x['date']['month']==now.month),None)
    require(row is not None and type(row.get('tx')) is int and row['tx']>=0,'No current-month vnStat TX')
    return row['tx']

def notify(c,subject,body,timeout=12):
    # Same authenticated Cloudflare sender/recipient and root-only token as R5, via tested add-on.
    p=subprocess.run(['/usr/bin/python3','-c',"import runpy,sys; runpy.run_path('/usr/local/sbin/hy2-disk-alert.py')['send_email'](sys.argv[1],sys.argv[2])",subject+'｜'+c['label'],body],timeout=timeout,check=True)

def check(mode):
    c=private_json(CONFIG); require(c.get('schema')==2 and c.get('limit')==LIMIT,'Invalid guard config')
    require(not STATE.parent.is_symlink() and STATE.parent.is_dir() and STATE.parent.stat().st_uid==0 and stat.S_IMODE(STATE.parent.stat().st_mode)==0o700,'Unsafe guard state directory')
    fd=os.open(LOCK,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'a+') as l:
        st=os.fstat(l.fileno()); require(stat.S_ISREG(st.st_mode) and st.st_uid==0 and stat.S_IMODE(st.st_mode)==0o600,'Unsafe guard lock')
        fcntl.flock(l,fcntl.LOCK_EX)
        old=private_json(STATE) if STATE.exists() or STATE.is_symlink() else None
        if old is not None: validate(old,c)
        if mode=='status':
            require(old is not None,'No guard state'); print(json.dumps(old,ensure_ascii=False,indent=2)); return
        require(old is not None or mode=='init','Missing state; do not silently reset quota')
        now=datetime.now(timezone.utc); keys=months(now); raw,boot=sample(c,now)
        seed=0; stamp=0 if old is None else old.get('reconciled',0)
        if old is None:
            btime=int(next(x.split()[1] for x in Path('/proc/stat').read_text().splitlines() if x.startswith('btime ')))
            require(months(datetime.fromtimestamp(btime,timezone.utc))==keys,'Initial boot crosses month boundary; manual baseline required')
            require(keys['utc']==keys['pacific'],'Initial UTC/Pacific month mismatch; install after both months roll over')
            seed=vnseed(c,now); stamp=int(time.time())
        elif mode!='gate' and (int(time.time())-stamp>=60 or boot!=old['boot'] or raw<old['raw']):
            try: seed=vnseed(c,now); stamp=int(time.time())
            except Exception as e: print('vnStat reconciliation unavailable; live counter continues:',type(e).__name__,flush=True)
        if old is not None and (boot!=old['boot'] or raw<old['raw']): print('COUNTER_EPOCH_CHANGE; retained prior monthly totals',flush=True)
        windows=advance(old,keys,boot,raw,seed)
        tripped=[k+':'+v['month'] for k,v in windows.items() if v['tx']>=LIMIT]
        notified=list(old.get('notified',[]))[-12:] if old else []
        s={'schema':2,'id':c['id'],'iface':c['iface'],'boot':boot,'raw':raw,'windows':windows,'limit':LIMIT,'tripped':tripped,'notified':notified,'reconciled':stamp,'updated':now.isoformat()}
        save(STATE,s)
        if mode=='gate': require(not tripped,'190 GB monthly limit reached; HY2 start denied'); return
        if not tripped: return
        print('EGRESS_LIMIT: '+json.dumps(windows),flush=True)
        # Do not let email or a failed stop block the shutdown request.
        try: subprocess.run(['systemctl','stop','hysteria-server.service'],timeout=8,check=False)
        except Exception as e: print('Stop:',type(e).__name__,flush=True)
        try:
            if any(k not in notified for k in tripped):
                body='月度本机TX达到190GB关机阈值。\n'+ '\n'.join(f'{k} {v["month"]}: {v["tx"]/1e9:.3f} GB' for k,v in windows.items())+'\n仅为本机计数，非云账单。临时IP可能改变。'
                notify(c,'VPS流量报告｜190GB自动关机',body)
                s['notified']=sorted(set(notified+tripped))[-12:]; save(STATE,s)
        except Exception as e: print('Shutdown notification not confirmed:',type(e).__name__,flush=True)
        finally: subprocess.run(['systemctl','--no-block','poweroff'],timeout=10,check=True)
        if mode=='init': raise RuntimeError('190 GB threshold already reached; shutdown requested')

def selftest():
    keys={'utc':'2026-12','pacific':'2026-12'}
    def ck(actual,expected): require(actual==expected,f'Test failure {actual!r} != {expected!r}')
    a=advance(None,keys,'b',100,120); ck(a['utc']['tx'],120); ck(a['pacific']['tx'],120)
    s={'windows':a,'boot':'b','raw':100}
    a=advance(s,keys,'b',150); ck(a['utc']['tx'],170); ck(a['pacific']['tx'],170)
    a=advance(s,keys,'new',20); ck(a['utc']['tx'],140)
    a=advance(s,keys,'b',5); ck(a['utc']['tx'],125)
    a=advance(s,{'utc':'2027-01','pacific':'2026-12'},'b',150); ck(a['utc']['tx'],50); ck(a['pacific']['tx'],170)
    a=advance(s,keys,'b',150,190); ck(a['utc']['tx'],190); ck(a['pacific']['tx'],170)
    a=advance({'windows':{k:{'month':m,'tx':LIMIT-1} for k,m in keys.items()},'boot':'b','raw':10},keys,'b',11); ck(a['utc']['tx'],LIMIT)
    try: advance(s,{'utc':'2026-11','pacific':'2026-12'},'b',150)
    except RuntimeError: pass
    else: raise RuntimeError('Clock reversal not rejected')
    ck(months(datetime(2027,1,1,1,tzinfo=timezone.utc)),{'utc':'2027-01','pacific':'2026-12'})
    ck(months(datetime(2027,1,1,9,tzinfo=timezone.utc)),{'utc':'2027-01','pacific':'2027-01'})
    ck(months(datetime(2027,7,1,7,tzinfo=timezone.utc)),{'utc':'2027-07','pacific':'2027-07'})
    print('GUARD_SELF_TEST PASS')
if __name__=='__main__':
    p=argparse.ArgumentParser(); p.add_argument('mode',choices=['init','run','gate','status','self-test']); a=p.parse_args()
    try:
        if a.mode=='self-test': selftest()
        else: check(a.mode)
    except Exception as e:
        print('GUARD_FAILED:',type(e).__name__,str(e) if isinstance(e,RuntimeError) else 'Inspect state/system logs',file=sys.stderr,flush=True)
        if a.mode=='run':
            # Counter/state failure is not grounds to power off, but do not keep proxying unmetered.
            subprocess.run(['systemctl','--no-block','stop','hysteria-server.service'],check=False,timeout=10)
        sys.exit(1)
