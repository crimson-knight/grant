# utf16_more.py NAME=PROGRAM...   Text order, writes and integrity_check, in each encoding; and #384 on files with known damage.
import sys,tempfile,lib
W=['','a','A','b','Zoe','zoe','é','Łukasz','ŁUKASZ','ß','Ω','中','日本','\uffff','\ue000','😀','😀a','🚀','\U00010000','a\ufb01','Ā','ā','\u0100b','\u0200','~','10','9',"it''s"]
MAKE=['CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, n TEXT COLLATE NOCASE, r TEXT COLLATE RTRIM)','CREATE INDEX t_n ON t(n, a)','CREATE INDEX t_d ON t(a DESC) WHERE id > 2','CREATE INDEX t_e ON t(substr(a, 1, 1), length(a))','CREATE TABLE w(k TEXT PRIMARY KEY, v) WITHOUT ROWID','CREATE TABLE c(x TEXT REFERENCES t(a) ON UPDATE CASCADE ON DELETE CASCADE)']+[f"INSERT INTO t(a, n, r) VALUES ('{w}', '{w}', '{w}  ')" for w in W]+['INSERT INTO w SELECT a, id FROM t','INSERT INTO c SELECT a FROM t WHERE id % 2']
Q=['SELECT a FROM t ORDER BY a','SELECT a FROM t ORDER BY a DESC','SELECT a FROM t NOT INDEXED ORDER BY a','SELECT n, a FROM t ORDER BY n, a','SELECT k FROM w ORDER BY k','SELECT min(a), max(a) FROM t','SELECT max(a) FROM t NOT INDEXED','SELECT lower(a), count(*) FROM t GROUP BY lower(a) ORDER BY 1','SELECT count(DISTINCT n) FROM t','SELECT a FROM t ORDER BY substr(a, 1, 1), length(a), a','SELECT x FROM c ORDER BY x','SELECT a FROM t UNION SELECT k FROM w ORDER BY 1',"SELECT a FROM t WHERE a LIKE 'a%' ORDER BY a","SELECT a FROM t WHERE a GLOB '😀*' ORDER BY a","SELECT a FROM t WHERE a BETWEEN 'b' AND '日本' ORDER BY id",'SELECT count(*) FROM c JOIN t ON t.a = c.x','SELECT count(*) FROM t JOIN w ON w.k > t.a','SELECT length(a), unicode(a) FROM t ORDER BY id']
for w in W:
    for o in ('=','<','>=','IS NOT'): Q.append(f"SELECT group_concat(id) FROM (SELECT id FROM t WHERE a {o} '{w}' ORDER BY id)")
    Q+=[f"SELECT id FROM t WHERE n = '{w}' ORDER BY id",f"SELECT v FROM w WHERE k = '{w}'",f"SELECT id FROM t WHERE r = '{w}'"]
WR=['PRAGMA foreign_keys = ON',"UPDATE t SET a = a || '😀' WHERE a > 'é'","DELETE FROM t WHERE a = 'zoe'","INSERT INTO t(a, n, r) VALUES ('中文', '中文', 'x'), ('𝄞', '𝄞', 'x')","INSERT INTO t(a) VALUES ('A') ON CONFLICT(a) DO UPDATE SET n = 'upserted'","INSERT OR REPLACE INTO w SELECT a, 7 FROM t WHERE a < 'b'","DELETE FROM w WHERE k BETWEEN '10' AND 'A'","UPDATE w SET k = k || 'z' WHERE k > 'é'","CREATE INDEX t_2 ON t(r, a)",'REINDEX','SELECT group_concat(a) FROM (SELECT a FROM t ORDER BY a)','PRAGMA integrity_check','PRAGMA foreign_key_check']
END=['PRAGMA integrity_check','PRAGMA foreign_key_check','SELECT hex(a), hex(n), hex(r) FROM t ORDER BY id','SELECT hex(k), v FROM w','SELECT hex(x) FROM c ORDER BY 1']
HEX=['SELECT hex(a) FROM t WHERE id = 3',"SELECT hex(CAST(a AS BLOB)) FROM t WHERE id = 3",'SELECT length(CAST(a AS BLOB)) FROM t WHERE id = 3','SELECT octet_length(a) FROM t WHERE id = 3']
BAD=[('duplicate key',["CREATE TABLE b(a UNIQUE, z)","INSERT INTO b VALUES (1, 1), (2, 2)","PRAGMA writable_schema = ON","CREATE TABLE d(a, z)","INSERT INTO d VALUES (1, 1), (1, 2)","CREATE INDEX di ON d(a)","UPDATE sqlite_schema SET sql = 'CREATE UNIQUE INDEX di ON d(a)' WHERE name = 'di'"]),
 ('NULL in NOT NULL',["CREATE TABLE b(a, z)","INSERT INTO b VALUES (NULL, 1), (2, NULL), (3, 3)","PRAGMA writable_schema = ON","UPDATE sqlite_schema SET sql = 'CREATE TABLE b(a NOT NULL, z NOT NULL)' WHERE name = 'b'"]),
 ('failed CHECK',["CREATE TABLE b(a CHECK(a > 5), z)","PRAGMA ignore_check_constraints = ON","INSERT INTO b VALUES (1, 1), (9, 9), (2, 2)"]),
 ('missing index rows',["CREATE TABLE b(a, z)","CREATE INDEX bi ON b(a) WHERE z > 1","INSERT INTO b VALUES (1, 1), (2, 2)","PRAGMA writable_schema = ON","UPDATE sqlite_schema SET sql = 'CREATE INDEX bi ON b(a) WHERE z > 0' WHERE name = 'bi'"]),
 ('wrong type in STRICT',["CREATE TABLE b(a INT, z TEXT)","INSERT INTO b VALUES ('x', 1), (2, 'y')","PRAGMA writable_schema = ON","UPDATE sqlite_schema SET sql = 'CREATE TABLE b(a INT, z TEXT) STRICT' WHERE name = 'b'"])]
P=[a.split('=',1) for a in sys.argv[1:]]
def new(): return tempfile.mkdtemp(prefix='g323.')+'/u.db'
for e in ('UTF-16le','UTF-16be','UTF-8'):
    for n,p in [('C',None)]+P:
        out=[]
        for journal in ('delete','wal'):
            d=new(); s=lib.Side(d); [s.run(q) for q in [f"PRAGMA encoding = '{e}'",f'PRAGMA journal_mode = {journal}']+MAKE]; s.close()
            s=lib.Side(d,p); out+=[(q,s.run(q)) for q in Q+WR]; s.close(); out+=[('C reads: '+q,lib.look(d,q+';')) for q in END]
        if p is None: want=out; print(e,'C itself:',[a for q,a in out if q.endswith('integrity_check')],'errors',sum(any('ERROR' in x for x in a) for _,a in out)); continue
        diff=[(q,a,b) for (q,a),(_,b) in zip(want,out) if a!=b]; print(f'{e} {n}: {len(diff)} of {len(out)} answers differ from C'); [print('     ',q[:100],'| C',str(a)[:110],'| Grant',str(b)[:110]) for q,a,b in diff[:40]]
for e in ('UTF-16le','UTF-8'):
    d=new(); s=lib.Side(d); [s.run(q) for q in [f"PRAGMA encoding = '{e}'"]+MAKE]; want=[s.run(q) for q in HEX]; s.close()
    for n,p in P: s=lib.Side(d,p); print('bytes of text',e,n,'| C',want,'| Grant',[s.run(q) for q in HEX]); s.close()
for name,make in BAD:
    d=new(); s=lib.Side(d); s.p.stdin.write(b'.dbconfig defensive off\n'); bad=[r for r in (s.run(q) for q in make) if any('ERROR' in x for x in r)]; s.close(); assert not bad,bad; checks=('PRAGMA integrity_check','PRAGMA quick_check','PRAGMA integrity_check(1)','PRAGMA integrity_check(b)')
    want=[lib.look(d,q+';') for q in checks]; print('#384',name,'| C',want[0])
    for n,p in P:
        s=lib.Side(d,p); got=[s.run(q) for q in checks]; s.close(); print('     ',n,'same' if got==want else f'DIFFERS {[(q,b) for q,a,b in zip(checks,want,got) if a!=b]}'[:330])
