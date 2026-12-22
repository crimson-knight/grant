. rt/env.sh
bv v0.32.1 srv; bv head srv2; bv m489 srv2; cp srv2-head srv-head; cp srv2-m489 srv-m489
cat > $T/at.py <<'P'
import subprocess,sys,shutil,os
C,T=sys.argv[1:3]
class Srv:
  def __init__(s,v): s.p=subprocess.Popen(['./srv-'+v],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
  def __call__(s,c,q):
    s.p.stdin.write((c+'\t'+q+'\n').encode()); s.p.stdin.flush(); o=[]
    while True:
      l=s.p.stdout.readline().decode().rstrip('\n')
      if l=='.': return o
      if not l.startswith('LOG'): o.append(l.strip()[:120])
def cq(db,q): p=subprocess.run([C,db,q],capture_output=True); return (p.stdout+p.stderr).decode().strip().replace('\n','; ')[:260]
k=0
names=['bob','Zed','amy','Dan','carl','Eve','fay','Gus','hal','Ivy']
for term in ["(email COLLATE NOCASE)","'email'"]:
  for jm in ['delete','wal']:
    old=Srv('v0.32.1'); f=T+'/o%s%d.db'%(jm,len(term)); old('a','open '+f)
    for q in ["CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT)","CREATE INDEX i ON users(%s)"%term]+["INSERT INTO users(email) VALUES('%s')"%n for n in names]: old('a',q)
    old('a','close'); cq(f,'PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode='+jm)
    for v in ['head','m489']:
      for who in ['another Grant process','the same process, another connection','C']:
        for between in ['nothing','a SELECT','BEGIN']:
          k+=1; g=T+'/w%d.db'%k; shutil.copy(f,g); m=Srv(v); b=Srv(v) if who[0]=='a' else m
          m('m','open %s.main'%g); m('m','CREATE TABLE x(y)'); m('m',"ATTACH '%s' AS old"%g)
          m('m',"INSERT INTO old.users(email) VALUES('Kim')")
          if who=='C': cq(g,'REINDEX')
          else: b('b','open '+g); r=b('b','REINDEX')
          if between[0]=='a': m('m',"SELECT id FROM users WHERE email='zed' COLLATE NOCASE")
          if between=='BEGIN': m('m','BEGIN')
          z=cq(g,'PRAGMA integrity_check') if between!='BEGIN' else 'ok'
          e1=m('m','epoch'); res=[m('m',"INSERT INTO old.users(email) VALUES('%s')"%n) for n in ['Lea']]; e2=m('m','epoch'); res+=[m('m',"INSERT INTO old.users(email) VALUES('%s')"%n) for n in ['aaa','Mia']]
          res.append(m('m',"DELETE FROM old.users WHERE id=3"))
          if between=='BEGIN': res.append(m('m','COMMIT'))
          print('%s | %s | %s | REINDEX by %s, then %s | before: %s | before the INSERT %s, after it %s | errors %d %s | C afterward: %s'%(term,jm,v,who,between,z[:30],e1,e2,len([x for x in res if x]),[x[0][:60] for x in res if x][:1],cq(g,'PRAGMA integrity_check'))); sys.stdout.flush()
P
python3 -I $T/at.py $C $T
