# attached.py NAME=PROGRAM...   Each script on C and on each program, main and the attached file with a rollback journal and in WAL mode.
# A is the side tested; B (another program: C's shell) has the attached file open as its main, M has the main file open.
import sys,os,tempfile,lib
S={}
S['489 other table written']=[('B','CREATE TABLE t(a)'),('B','INSERT INTO t VALUES(1)'),('A',"INSERT INTO aux.t VALUES('mine')"),('B','DROP TABLE t'),('B','CREATE TABLE other(b)'),('B',"INSERT INTO other VALUES('theirs')"),('A',"INSERT INTO aux.t VALUES('mine')"),('B','SELECT * FROM other')]
S['489 other table emptied']=[('B','CREATE TABLE t(a)'),('B','INSERT INTO t VALUES(1)'),('A','DELETE FROM aux.t'),('B','DROP TABLE t'),('B','CREATE TABLE other(b)'),('B',"INSERT INTO other VALUES('theirs')"),('A','DELETE FROM aux.t'),('B','SELECT * FROM other')]
S['489 other table updated']=[('B','CREATE TABLE t(a)'),('B','INSERT INTO t VALUES(1)'),('A',"UPDATE aux.t SET a = 'mine'"),('B','DROP TABLE t'),('B','CREATE TABLE other(b)'),('B',"INSERT INTO other VALUES('theirs')"),('A',"UPDATE aux.t SET a = 'mine'"),('B','SELECT * FROM other')]
S['489 new unique index']=[('B','CREATE TABLE t(a)'),('A',"INSERT INTO aux.t VALUES('mine')"),('B','CREATE UNIQUE INDEX i ON t(a)'),('A',"INSERT INTO aux.t VALUES('mine')"),('B','SELECT count(*) FROM t')]
x=[('B','CREATE TABLE x(id INTEGER PRIMARY KEY, q)'),('B','INSERT INTO x VALUES(1, 10)')]
R=('A','SELECT * FROM aux.x')
S['498 old rows after insert']=x+[R,('B','INSERT INTO x VALUES(2, 20)'),R,R]
S['498 old rows after delete']=x+[R,('B','DELETE FROM x'),R,R]
S['498 old rows after BEGIN']=x+[R,('B','UPDATE x SET q = 100'),('A','BEGIN'),R,('A','UPDATE aux.x SET q = q + 1'),('A','COMMIT'),R]
S['498 write after old read']=x+[('B','INSERT INTO x SELECT value, value FROM generate_series(2, 400)'),('A','SELECT count(*), sum(q) FROM aux.x'),('B','DELETE FROM x WHERE id > 5'),('B','CREATE INDEX iq ON x(q)'),('A','SELECT count(*), sum(q) FROM aux.x'),('A','INSERT INTO aux.x VALUES(900, 900)'),('A','SELECT count(*), sum(q) FROM aux.x')]
S['505 detach and attach']=x+[R,('A','DETACH aux'),('A','ATTACH @AUX AS aux'),R,('A','INSERT INTO aux.x(q) VALUES(7)'),('A','DETACH aux'),('A','ATTACH @AUX AS aux'),('A','INSERT INTO aux.x(q) VALUES(7)'),R]
S['506 lost change']=x+[('A','BEGIN'),R,('B','UPDATE x SET q = 100'),('A','UPDATE aux.x SET q = 11'),('A','COMMIT'),('A','ROLLBACK'),R]
S['506 lost change, q + 1']=x+[('A','BEGIN'),R,('B','UPDATE x SET q = 100'),('A','UPDATE aux.x SET q = q + 1'),R,('A','COMMIT'),('A','ROLLBACK'),R]
S['506 a write to main keeps the snapshot']=x+[('A','CREATE TABLE m(a)'),('A','BEGIN'),R,('B','UPDATE x SET q = 100'),('A','INSERT INTO m VALUES(1)'),R,('A','COMMIT'),('A','ROLLBACK'),R]
S['512 main write leaves the file free']=x+[('A','CREATE TABLE m(a)'),('A','BEGIN'),('A','INSERT INTO main.m VALUES (1)'),('B','UPDATE x SET q = 100'),('A','COMMIT'),R]
S['512 busy file, write to main']=x+[('A','CREATE TABLE m(a)'),('B','BEGIN IMMEDIATE'),('A','INSERT INTO main.m VALUES (1)'),('B','COMMIT'),('A','SELECT * FROM m')]
S['512 BEGIN IMMEDIATE locks both']=x+[('A','BEGIN IMMEDIATE'),('B','UPDATE x SET q = 100'),('A','COMMIT'),R]
S['512 a trigger writes the other table']=x+[R,('A','CREATE TABLE m(a)'),('A','CREATE TEMP TRIGGER z AFTER INSERT ON main.m BEGIN UPDATE x SET q = q + 1; END'),('A','BEGIN'),('A','INSERT INTO main.m VALUES (1)'),('B','UPDATE x SET q = 100'),('A','COMMIT'),R]
two=x+[('A','CREATE TABLE t(id INTEGER PRIMARY KEY, q)'),('A','INSERT INTO t VALUES(1, 10)'),('B','BEGIN'),('B','SELECT * FROM x'),('A','BEGIN'),('A','UPDATE main.t SET q = 11'),('A','UPDATE aux.x SET q = 11'),('A','COMMIT')]
S['513 COMMIT again']=two+[('B','COMMIT'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t'),R]
S['513 ROLLBACK']=two+[('A','ROLLBACK'),('B','COMMIT'),('A','SELECT q FROM t'),R]
S['516 a temp read leaves main free']=x+[('A','CREATE TABLE t(q)'),('A','INSERT INTO t VALUES(1)'),('A','CREATE TEMP TABLE scratch(a)'),('A','BEGIN'),('A','SELECT * FROM temp.scratch'),('M','UPDATE t SET q = 100'),('A','UPDATE main.t SET q = 11'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t')]
S['516 a read of aux leaves main free']=x+[('A','CREATE TABLE t(q)'),('A','INSERT INTO t VALUES(1)'),('A','BEGIN'),R,('M','UPDATE t SET q = 100'),('A','UPDATE main.t SET q = 11'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t')]
S['384 integrity_check of aux']=x+[('A','PRAGMA aux.integrity_check'),('B','INSERT INTO x VALUES(2, 20)'),('A','PRAGMA aux.integrity_check'),('A','PRAGMA integrity_check')]
# Where #535 (foreign keys) and #539 (locks for each file) meet.
K=[('A','PRAGMA foreign_keys = ON'),('A','CREATE TABLE main.p(id INTEGER PRIMARY KEY)'),('A','CREATE TABLE main.c(id INTEGER PRIMARY KEY, r REFERENCES p ON DELETE CASCADE)'),('A','INSERT INTO p VALUES(1), (2)'),('A','INSERT INTO c VALUES(1, 1), (2, 2)'),('B','CREATE TABLE log(a)'),('A','SELECT * FROM aux.log'),('A','CREATE TEMP TRIGGER z AFTER DELETE ON main.c BEGIN INSERT INTO log VALUES(old.id); END')]
S['merge: DROP fires a trigger that writes aux']=K+[('A','DROP TABLE main.p'),('A','SELECT * FROM aux.log')]
S['merge: the same in a transaction, rolled back']=K+[('A','BEGIN'),('A','DROP TABLE main.p'),('B','INSERT INTO log VALUES(99)'),('A','SELECT * FROM aux.log'),('A','ROLLBACK'),('A','SELECT * FROM aux.log'),('A','SELECT * FROM main.c')]
S['merge: the same, aux locked by another']=K+[('B','BEGIN IMMEDIATE'),('A','DROP TABLE main.p'),('B','COMMIT'),('A','SELECT * FROM main.c'),('A','DROP TABLE main.p')]
S['merge: DELETE cascades into a trigger that writes aux']=K+[('B','BEGIN IMMEDIATE'),('A','DELETE FROM main.p WHERE id = 1'),('B','COMMIT'),('A','DELETE FROM main.p WHERE id = 1')]
D=[('A','PRAGMA foreign_keys = ON'),('A','CREATE TABLE main.m(a)'),('A','CREATE TABLE aux.p(id INTEGER PRIMARY KEY)'),('A','CREATE TABLE aux.c(id INTEGER PRIMARY KEY, r REFERENCES p DEFERRABLE INITIALLY DEFERRED)')]
S['merge: COMMIT refused for a row in aux']=D+[('A','BEGIN'),('A','INSERT INTO main.m VALUES(1)'),('A','INSERT INTO aux.c VALUES(1, 7)'),('A','COMMIT'),('B','SELECT count(*) FROM c'),('M','SELECT count(*) FROM m'),('A','INSERT INTO aux.p VALUES(7)'),('A','COMMIT')]
S['merge: only aux is written, refused']=D+[('A','BEGIN'),('A','INSERT INTO aux.c VALUES(1, 7)'),('M','INSERT INTO m VALUES(5)'),('A','COMMIT'),('A','ROLLBACK')]
S['merge: aux joins after the savepoint']=D+[('A','BEGIN'),('A','INSERT INTO main.m VALUES(1)'),('A','SAVEPOINT s'),('A','INSERT INTO aux.c VALUES(1, 7)'),('A','ROLLBACK TO s'),('A','COMMIT')]
S['merge: savepoint before any write, kept row']=D+[('A','SAVEPOINT o'),('A','INSERT INTO aux.c VALUES(1, 7)'),('A','SAVEPOINT i'),('A','INSERT INTO aux.p VALUES(7)'),('A','ROLLBACK TO i'),('A','RELEASE o'),('A','INSERT INTO aux.p VALUES(7)'),('A','RELEASE o')]
S['merge: COMMIT locked, then a lost row, then again']=D+[('B','BEGIN'),('B','SELECT * FROM p'),('A','BEGIN'),('A','INSERT INTO main.m VALUES(1)'),('A','INSERT INTO aux.p VALUES(7)'),('A','INSERT INTO aux.c VALUES(1, 7)'),('A','COMMIT'),('A','DELETE FROM aux.p'),('A','COMMIT'),('B','COMMIT'),('A','COMMIT'),('A','INSERT INTO aux.p VALUES(7)'),('A','COMMIT')]
S['merge: a failed DELETE in aux, #490']=[('A','PRAGMA foreign_keys = ON'),('A','CREATE TABLE aux.p(id INTEGER PRIMARY KEY)'),('A','CREATE TABLE aux.c(id INTEGER PRIMARY KEY, r REFERENCES p ON DELETE CASCADE)'),('A',"CREATE TRIGGER aux.t AFTER DELETE ON c WHEN old.id = 2 BEGIN SELECT RAISE(FAIL, 'stop'); END"),('A','INSERT INTO aux.p VALUES(1)'),('A','INSERT INTO aux.c VALUES(1, 1), (2, 1), (3, 1)'),('A','BEGIN'),('A','DELETE FROM aux.p'),('A','SELECT * FROM aux.c'),('A','COMMIT'),('A','ROLLBACK')]
# CREATE TABLE AS reads its files under a lock, and a transaction keeps it.
for name,q in (('main','CREATE TABLE main.made2 AS SELECT * FROM aux.x'),('temp','CREATE TEMP TABLE made2 AS SELECT * FROM aux.x'),('aux','CREATE TABLE aux.made2 AS SELECT * FROM aux.x')):
    S['CTAS into '+name+', then another writes']=x+[R,('A','BEGIN'),('A',q),('B','UPDATE x SET q = 100'),R,('A','UPDATE aux.x SET q = q + 1'),('A','COMMIT'),('A','ROLLBACK'),R]
    S['CTAS into '+name+', aux locked by another']=x+[R,('B','BEGIN EXCLUSIVE'),('B','UPDATE x SET q = 100'),('A',q),('B','COMMIT'),('A','SELECT count(*) FROM made2')]
for name,q in (('main','CREATE TABLE main.made2 AS SELECT * FROM aux.x'),('temp','CREATE TEMP TABLE made2 AS SELECT * FROM aux.x')):
    S['CTAS into '+name+', source changed since the last read']=x+[('B','INSERT INTO x SELECT value, value FROM generate_series(2, 3000)'),('A','SELECT count(*), sum(q) FROM aux.x'),('B','UPDATE x SET q = q + 1'),('A',q),('A','SELECT count(*), sum(q) FROM made2'),('B','DELETE FROM x WHERE id % 2'),('A',q.replace('made2','made3')),('A','SELECT count(*), sum(q) FROM made3')]
S['CTAS from main, then another writes main']=[('A','CREATE TABLE t(q)'),('A','INSERT INTO t VALUES(1)'),('A','BEGIN'),('A','CREATE TEMP TABLE made2 AS SELECT * FROM t'),('M','UPDATE t SET q = 100'),('A','SELECT q FROM t'),('A','UPDATE t SET q = q + 1'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t')]
S['CTAS from main, main locked by another']=[('A','CREATE TABLE t(q)'),('A','INSERT INTO t VALUES(1)'),('M','BEGIN EXCLUSIVE'),('M','UPDATE t SET q = 100'),('A','CREATE TEMP TABLE made2 AS SELECT * FROM t'),('M','COMMIT'),('A','SELECT count(*) FROM made2')]
S['CTAS, then DETACH in the transaction']=x+[R,('A','BEGIN'),('A','CREATE TABLE main.made2 AS SELECT * FROM aux.x'),('A','DETACH aux'),('A','COMMIT')]
# #401: the main file and the attached one hold a table of the same name, m. #357: a PRAGMA meant for the attached file.
N=[('M','CREATE TABLE m(x, y)'),('M',"INSERT INTO m VALUES (1, 'main'), (2, 'main')"),('B','CREATE TABLE t1(a)'),('B','CREATE TABLE m(x, y)'),('B',"INSERT INTO m VALUES (3, 'aux')"),('B','CREATE TABLE stock(id)'),('B','INSERT INTO stock VALUES (1), (2), (3)'),('B','CREATE TABLE log(z)')]
T='CREATE TRIGGER w AFTER INSERT ON t1 BEGIN '
S['401 DELETE by a trigger']=N+[('B',T+'DELETE FROM stock WHERE id IN (SELECT x FROM m); END'),('A','INSERT INTO aux.t1 VALUES (1)')]
S['401 UPDATE by a trigger']=N+[('B',T+'UPDATE stock SET id = id + 10 WHERE id IN (SELECT x FROM m); END'),('A','INSERT INTO aux.t1 VALUES (1)')]
S['401 INSERT by a trigger']=N+[('B',T+'INSERT INTO log SELECT y FROM m; END'),('A','INSERT INTO aux.t1 VALUES (1)')]
S['401 way around: other names']=[(w,q.replace('TABLE m(','TABLE mm(').replace('INTO m ','INTO mm ') if w=='M' else q) for w,q in N]+[('B',T+'DELETE FROM stock WHERE id IN (SELECT x FROM m); END'),('A','INSERT INTO aux.t1 VALUES (1)')]
S['401 a foreign key in the attached file']=[('A','PRAGMA foreign_keys = ON'),('A','CREATE TABLE p(id INTEGER PRIMARY KEY)'),('A','INSERT INTO p VALUES (1)'),('A','CREATE TABLE aux.p(id INTEGER PRIMARY KEY)'),('A','CREATE TABLE aux.c(x REFERENCES p(id) ON DELETE CASCADE)'),('A','INSERT INTO aux.c VALUES (1)'),('A','INSERT INTO aux.p VALUES (1), (2)'),('A','INSERT INTO aux.c VALUES (1), (2)'),('A','DELETE FROM aux.p WHERE id = 1')]
S['357 user_version of the attached file']=[('A','PRAGMA aux.user_version = 9'),('A','PRAGMA aux.user_version'),('A','PRAGMA main.user_version'),('B','PRAGMA user_version'),('M','PRAGMA user_version')]
S['357 application_id of the attached file']=[('A','PRAGMA aux.application_id = 9'),('A','PRAGMA aux.application_id'),('A','PRAGMA main.application_id'),('B','PRAGMA application_id'),('M','PRAGMA application_id')]
# The second small finding on #539: a constant ORDER BY with a subquery on the attached file, in a transaction.
for name,q in (('constant with a subquery','SELECT 1 ORDER BY (SELECT q FROM aux.x LIMIT 1)'),('main table, subquery','SELECT count(*) FROM main.made ORDER BY (SELECT q FROM aux.x LIMIT 1)'),('way around, left out','SELECT 1'),('way around, left out, main table','SELECT count(*) FROM main.made'),('sorted rows','SELECT value FROM (SELECT 1 AS value UNION ALL SELECT 2) ORDER BY (SELECT q FROM aux.x LIMIT 1), value')):
    S['ORDER BY '+name+', another writes']=x+[('A','BEGIN'),('A',q),('B','UPDATE x SET q = 100'),('A','COMMIT'),('B','UPDATE x SET q = q + 1')]
    S['ORDER BY '+name+', DETACH']=x+[('A','BEGIN'),('A',q),('A','DETACH aux'),('A','COMMIT')]
    S['ORDER BY '+name+', no transaction']=x+[('A',q),('B','UPDATE x SET q = 100'),('A','DETACH aux')]
if os.environ.get('ONLY'): S={k:v for k,v in S.items() if k.startswith(os.environ['ONLY'])}
def one(program,script,mode,encoding):
    d=tempfile.mkdtemp(prefix='g323.'); main,aux=d+'/main.db',d+'/aux.db'
    for f in (main,aux): lib.look(f,f"PRAGMA encoding = '{encoding}'; PRAGMA journal_mode = {mode}; CREATE TABLE made(a);")
    side={'A':lib.Side(main,program),'B':lib.Side(aux),'M':lib.Side(main)}; side['A'].run(f"ATTACH '{aux}' AS aux")
    out=[(w,q,side[w].run(q.replace('@AUX',f"'{aux}'"))) for w,q in script]
    for s in side.values(): s.close()
    for f in (main,aux):
        out.append(('file',os.path.basename(f),lib.look(f,'PRAGMA integrity_check;')+[l for t in lib.look(f,"SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name;") for l in [t+':']+lib.look(f,f'SELECT * FROM "{t}" ORDER BY 1;')]))
    return out
programs=[a.split('=',1) for a in sys.argv[1:]]; bad={n:0 for n,_ in programs}; total=0
for encoding in ('UTF-8','UTF-16le'):
  for mode in ('delete','wal'):
    for name,script in S.items():
        want=one(None,script,mode,encoding); total+=1; cells=[]
        for n,p in programs:
            got=one(p,script,mode,encoding); diff=[(w,q,a,b) for (w,q,a),(_,_,b) in zip(want,got) if a!=b]
            cells.append(f'{n}: same' if not diff else f'{n}: DIFFERS ({len(diff)})')
            if diff: bad[n]+=1; w,q,a,b=diff[-1] if diff[-1][0]=='file' else diff[0]; cells[-1]+=f' {w} {q[:44]} | C {a[:6]} | Grant {b[:6]}'
        print(f'{encoding} {mode} {name}\n     '+'\n     '.join(cells),flush=True)
print('\n'.join(f'{n}: {b} of {total} scripts differ from C' for n,b in bad.items()))
