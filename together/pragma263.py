# pragma263.py NAME=PROGRAM...   #263: the schema argument of pragma functions and statements for an attached file, and the ways around.
import sys,tempfile,lib
P=[a.split('=',1) for a in sys.argv[1:]]
d=tempfile.mkdtemp(prefix='g263.'); m,q=d+'/main.db',d+'/q.db'
def c(db,sqls):
    s=lib.Side(db)
    for x in sqls:
        r=s.run(x)
        if any('ERROR' in l for l in r): print('SETUP',x,r)
    s.close()
c(m,['CREATE TABLE par(id INTEGER PRIMARY KEY)','CREATE TABLE c(id INTEGER PRIMARY KEY, p REFERENCES par(id))','CREATE INDEX ci ON c(p)','INSERT INTO par VALUES(1)','INSERT INTO c VALUES(1,1)','CREATE TABLE only_main(z REFERENCES par(id))','CREATE INDEX omi ON only_main(z)'])
c(q,['.dbconfig defensive off\nSELECT 1','PRAGMA foreign_keys = OFF','CREATE TABLE par(id INTEGER PRIMARY KEY)','CREATE TABLE c(id INTEGER PRIMARY KEY, other TEXT, p REFERENCES par(id))','CREATE INDEX ci ON c(other) WHERE 0','INSERT INTO par VALUES(1)',"INSERT INTO c VALUES(1,'a',1),(2,'b',1),(3,'c',7),(4,'d',8)",'CREATE TABLE only_q(y REFERENCES par(id))','CREATE INDEX oqi ON only_q(y)','PRAGMA writable_schema = ON',"UPDATE sqlite_schema SET sql = 'CREATE INDEX ci ON c(other)' WHERE name = 'ci'"])
print('C on q.db as main:',lib.look(q,'PRAGMA integrity_check;'),lib.look(q,'PRAGMA foreign_key_check;'))
F={'foreign_key_check':['c','only_q','only_main'],'table_info':['c','only_q','only_main'],'table_xinfo':['c','only_q','only_main'],'index_list':['c','only_q','only_main'],'foreign_key_list':['c','only_q','only_main'],'index_info':['ci','oqi','omi'],'index_xinfo':['ci','oqi','omi'],'integrity_check':['c','only_q','only_main'],'quick_check':['c','only_q','only_main']}
Q=[]
for f,names in F.items():
    for n in names: Q+=[(f,'function',f"SELECT * FROM pragma_{f}('{n}', 'q')"),(f,'statement',f'PRAGMA q.{f}({n})')]
for f in ('integrity_check','quick_check','foreign_key_check'): Q+=[(f,'statement, no table',f'PRAGMA q.{f}'),(f,'function, no table',f"SELECT * FROM pragma_{f}(NULL, 'q')"),(f,'function, hidden column',f"SELECT * FROM pragma_{f} WHERE schema = 'q'")]
own=[f'SELECT * FROM pragma_{f}(\'{n[0]}\')' for f,n in F.items()]+['PRAGMA integrity_check','PRAGMA quick_check']
def run(p,db,sqls):
    s=lib.Side(db,p); r=[s.run(x) for x in sqls]; s.close(); return r
A=["ATTACH '%s' AS q"%q]; ref=run(None,m,A+[x for _,_,x in Q])[1:]; ref_own=run(None,q,own)
for n,p in P:
    got=run(p,m,A+[x for _,_,x in Q])[1:]; t={}
    print('=263',n)
    for (f,k,x),a,b in zip(Q,ref,got):
        v=t.setdefault((f,k),[0,0]); v[1]+=1
        if a!=b: v[0]+=1; print('   DIFFERS',x,'| C',str(a)[:150],'| Grant',str(b)[:150])
    for (f,k),(x,y) in t.items(): print(f'   {f}, {k}: {x} of {y} differ')
    for x,a,b in zip(own,ref_own,run(p,q,own)): print('   own connection',x,'same' if a==b else f'DIFFERS C {str(a)[:150]} | Grant {str(b)[:150]}')
