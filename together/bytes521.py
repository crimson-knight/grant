# bytes521.py NAME=PROGRAM...   #521, the direction text to bytes: what a query answers, what a write stores, and what C finds in the file afterward.
import sys,tempfile,lib
P=[a.split('=',1) for a in sys.argv[1:]]
X={'hex(a)':'hex(a)','CAST(a AS BLOB)':'CAST(a AS BLOB)','length(CAST(a AS BLOB))':'length(CAST(a AS BLOB))','octet_length(a)':'octet_length(a)','substr(CAST(a AS BLOB), 1, 1)':'substr(CAST(a AS BLOB), 1, 1)',"a || x'41'":"a || x'41'",'unhex(hex(a))':'unhex(hex(a))','quote(CAST(a AS BLOB))':'quote(CAST(a AS BLOB))','length(a)':'length(a)','lower(a)':'lower(a)','unicode(a)':'unicode(a)','CAST(CAST(a AS BLOB) AS TEXT)':'CAST(CAST(a AS BLOB) AS TEXT)','json_quote(a)':'json_quote(a)','a':'a'}
T="CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, k)"
def forms(e):
    yield 'query',[T,"INSERT INTO t(a) VALUES ('ab'), ('é')"],[f'SELECT quote({e}) FROM t']
    yield 'stored by INSERT SELECT',[T,"INSERT INTO t(a) VALUES ('ab'), ('é')",'CREATE TABLE s(v)'],[f'INSERT INTO s SELECT {e} FROM t']
    yield 'stored by UPDATE',[T,"INSERT INTO t(a) VALUES ('ab'), ('é')"],[f'UPDATE t SET k = {e}']
    yield 'index',[T,f'CREATE INDEX i ON t({e})',"INSERT INTO t(a) VALUES ('ab'), ('é')"],["INSERT INTO t(a) VALUES ('new'), ('ł')","UPDATE t SET a = 'zz' WHERE id = 1",'DELETE FROM t WHERE id = 2']
    yield 'index made by the program',[T,"INSERT INTO t(a) VALUES ('ab'), ('é')"],[f'CREATE INDEX i ON t({e})']
    yield 'partial index',[T,f'CREATE INDEX i ON t(a) WHERE length({e}) > 3',"INSERT INTO t(a) VALUES ('ab'), ('é')"],["INSERT INTO t(a) VALUES ('new'), ('ł'), ('long one')"]
    yield 'STORED column',[f'CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, k AS ({e}) STORED)',"INSERT INTO t(a) VALUES ('ab'), ('é')"],["INSERT INTO t(a) VALUES ('new'), ('ł')"]
    yield 'CHECK',[f'CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, k, CHECK(length({e}) < 4))'],["INSERT INTO t(a) VALUES ('new')","INSERT INTO t(a) VALUES ('a')"]
READ=['PRAGMA integrity_check','SELECT id, quote(a), quote(k) FROM t ORDER BY id']
for enc in ('UTF-16le','UTF-16be','UTF-8'):
    seen={n:{} for n,_ in P}
    for e in X:
        for name,make,do in forms(e):
            res=[]
            for n,p in [('C',None)]+P:
                d=tempfile.mkdtemp(prefix='g323.')+'/b.db'; s=lib.Side(d); err=[r for r in (s.run(q) for q in [f"PRAGMA encoding = '{enc}'"]+make) if any('ERROR' in x for x in r)]; s.close()
                s=lib.Side(d,p); out=[(q,s.run(q)) for q in do]; s.close(); out+=[('C reads: '+q,lib.look(d,q+';')) for q in READ+(['SELECT quote(v) FROM s'] if name=='stored by INSERT SELECT' else [])]; res.append((n,out))
            for n,out in res[1:]:
                diff=[(q,a,b) for (q,a),(_,b) in zip(res[0][1],out) if a!=b]
                if diff:
                    q,a,b=next((x for x in diff if 'integrity' in x[0]),diff[0]); seen[n].setdefault(name,[]).append(f'{e}: {q[:60]} | C {str(a)[:110]} | Grant {str(b)[:130]}')
    for n in seen:
        print(f'=521 {enc} {n}: {sum(map(len,seen[n].values()))} of {len(X)*8} differ')
        for name,l in seen[n].items(): print('   ',name); [print('       ',x) for x in l]
