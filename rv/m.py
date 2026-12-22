# ordinary tables and indexes only: Grant (file attached, or opened as main) and C take turns; a model holds the right rows
import subprocess,sys,random,sqlite3,collections
C,T,V,N=sys.argv[1:5]; N=int(N)
class Srv:
  def __init__(s,v): s.p=subprocess.Popen(['./srv-'+v],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
  def __call__(s,c,q):
    s.p.stdin.write((c+'\t'+q+'\n').encode()); s.p.stdin.flush(); o=[]
    while True:
      l=s.p.stdout.readline().decode().rstrip('\n')
      if l=='.': return o
      if not l.startswith('LOG'): o.append(l.strip()[:150])
  def end(s): s.p.stdin.close(); s.p.wait(); s.p.stdout.close()
def cq(db,q): p=subprocess.run([C,db,q],capture_output=True); return (p.stdout+p.stderr).decode().strip()
seen=collections.Counter()
for v in V.split(','):
  for how in ['main','attached']:
    for jm in ['delete','wal']:
      for ddl in [False,True]:
        st=collections.Counter()
        for seed in sorted(range(N),key=lambda x: x not in (25,26)):
          r=random.Random(seed); g='%s/%s%s%s%d%d.db'%(T,v,how,jm,ddl,seed); mod=sqlite3.connect(':memory:'); mod.isolation_level=None
          mk=["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT)","CREATE INDEX i ON t(a)"]+["INSERT INTO t VALUES(%d,'%s')"%(i,r.choice('abcdefgh')*r.randrange(1,40)) for i in range(1,40)]
          for q in mk: mod.execute(q)
          cq(g,'PRAGMA journal_mode=%s;'%jm+';'.join(mk)); m=Srv(v); t='t'
          if how=='main': m('m','open '+g)
          else: m('m','open %s.main'%g); m('m','CREATE TABLE x(y)'); m('m',"ATTACH '%s' AS old"%g); t='old.t'
          log=[]; kind=None
          for step in range(12):
            i=r.randrange(1,60); a=r.choice('abcdefgh')*r.randrange(1,40)
            q=r.choice(["INSERT OR REPLACE INTO %%s VALUES(%d,'%s')"%(i,a),"DELETE FROM %%s WHERE id=%d"%i,"UPDATE %%s SET a='%s' WHERE id=%d"%(a,i),"SELECT count(*), sum(id) FROM %s"])
            if ddl and r.random()<.2: q=r.choice(['CREATE INDEX IF NOT EXISTS k ON t(a,id)','DROP INDEX IF EXISTS k','DROP INDEX IF EXISTS i','CREATE INDEX IF NOT EXISTS i ON t(a)','REINDEX']); o=cq(g,q); mod.execute(q); log.append('C: '+q); 
            elif r.random()<.4 and q[0]!='S': o=cq(g,q%'t'); mod.execute(q%'t'); log.append('C: '+q%'t')
            else:
              o=m('m',q%t); w=['|'.join(map(str,x)) for x in mod.execute(q%'t').fetchall()]; log.append('Grant: '+q%t+' -> '+str(o))
              if any('ERROR' in x for x in o): kind='statement fails: '+o[0][:60]; break
              if o!=w: kind='SELECT answers an old state'; st[kind]+=1; seen[kind]+=1; kind=None
          m.end(); rows=cq(g,"SELECT id,a FROM t NOT INDEXED ORDER BY id").split('\n'); w=['%s|%s'%x for x in mod.execute('SELECT id,a FROM t ORDER BY id')]; ic=cq(g,'PRAGMA integrity_check')
          if kind is None and rows!=w: kind='ROWS LOST OR WRONG'
          if ic!='ok': kind=(kind+' and ' if kind else '')+'FILE DAMAGED: '+ic.split('\n')[0][:40].translate({48+d:35 for d in range(10)})
          if kind: st[kind]+=1; print('   seed',seed,v,how,jm,kind)
          if kind and seen[(how,jm,kind)]<1: seen[(how,jm,kind)]+=1; print('   e.g. %s %s %s seed %d: %s'%(v,how,jm,seed,' ; '.join(log)[-900:]))
        print('%s | %s | %s | %s | %s'%(v,how,jm,'with schema changes by C' if ddl else 'rows only',dict(st) or 'all right')); sys.stdout.flush()
