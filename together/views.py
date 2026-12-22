# views.py NAME=PROGRAM...   table_info, table_xinfo and their functions on views, and the way around by a query's column names.
import sys,tempfile,lib
P=[a.split('=',1) for a in sys.argv[1:]]
d=tempfile.mkdtemp(prefix='gview.'); m,q=d+'/main.db',d+'/q.db'
MAIN=["CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x', price REAL, big VARCHAR(20))",'CREATE TABLE u(id INTEGER, note)',"INSERT INTO t VALUES(1,'a',2.5,'b')",
 'CREATE VIEW v AS SELECT id, name FROM t','CREATE VIEW star AS SELECT * FROM t','CREATE VIEW named(a, b) AS SELECT id, price FROM t','CREATE VIEW on_view AS SELECT * FROM named','CREATE VIEW on_view2 AS SELECT b AS cost, a FROM on_view',
 "CREATE VIEW expr AS SELECT count(*), name || 'x' AS full, upper(name), price * 2 AS twice, CAST(id AS TEXT) AS c, 1 FROM t",'CREATE VIEW twice AS SELECT t.id, u.id, t.id FROM t JOIN u','CREATE VIEW both AS SELECT id, name FROM t UNION SELECT id, note FROM u','CREATE VIEW "odd name" AS SELECT id AS "a b" FROM t','CREATE VIEW grouped AS SELECT name, sum(price) AS total FROM t GROUP BY name',
 'CREATE VIEW cte AS WITH x(k) AS (SELECT id FROM t) SELECT k FROM x','CREATE VIEW broken AS SELECT z FROM gone']
QF=['CREATE TABLE w(k INTEGER PRIMARY KEY, label TEXT)','CREATE VIEW only_q AS SELECT k, label FROM w','CREATE VIEW v AS SELECT label AS other FROM w']
def c(db,l):
    s=lib.Side(db)
    for x in l:
        r=s.run(x)
        if any('ERROR' in y for y in r): print('SETUP',x,r)
    s.close()
c(m,MAIN); c(q,QF)
A=["ATTACH '%s' AS q"%q,'CREATE TEMP VIEW tv AS SELECT id, big FROM main.t']
V=['t','v','star','named','on_view','on_view2','expr','twice','both','odd name','grouped','cte','broken','tv','only_q']; Q=[]
for v in V:
    for f in ('table_info','table_xinfo'): Q+=[(v,f'PRAGMA {f}("{v}")'),(v,f"SELECT * FROM pragma_{f}('{v}')")]
Q+=[('only_q','PRAGMA q.table_info(only_q)'),('only_q',"SELECT * FROM pragma_table_info('only_q', 'q')"),('v in q','PRAGMA q.table_info(v)'),('v in q',"SELECT * FROM pragma_table_info('v', 'q')"),('tv','PRAGMA temp.table_info(tv)'),
 ('tool',"SELECT m.name, p.name, p.type FROM sqlite_schema m JOIN pragma_table_info(m.name) p WHERE m.type = 'view' AND m.name <> 'broken' ORDER BY m.name, p.cid"),('table_list','PRAGMA main.table_list'),('table_list','PRAGMA q.table_list')]
def run(p,l):
    s=lib.Side(m,p); r=[s.run(x) for x in A+l][len(A):]; s.close(); return r
ref=run(None,[x for _,x in Q]); print('C:'); [print('   ',x,a) for (v,x),a in zip(Q,ref)]
W=[('t','t'),('v','v')]+[(v,'"%s"'%v) for v in V[2:]]+[('v in q','q.v')]
want={v:[r.split('|')[1] for r in a] for (v,x),a in reversed(list(zip(Q,ref))) if 'table_info' in x and v not in('tool','broken')}
for n,p in P:
    print('=view',n); k=0
    for (v,x),a,b in zip(Q,ref,run(p,[x for _,x in Q])):
        if a!=b: k+=1; print('   DIFFERS',x,'| C',str(a)[:200],'| Grant',str(b)[:200])
    print(f'   {k} of {len(Q)} differ')
    got=run(p,[f'@@names SELECT * FROM {w} LIMIT 0' for _,w in W])
    for (v,w),g in zip(W,got): print('   names by LIMIT 0',w,'same' if g==['|'.join(want.get(v,[]))] else f'OTHER C {want.get(v)} | Grant {g}')
