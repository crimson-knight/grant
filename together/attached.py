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
S['512 a trigger writes the other table']=x+[('A','CREATE TABLE m(a)'),('A','CREATE TEMP TRIGGER z AFTER INSERT ON main.m BEGIN UPDATE x SET q = q + 1; END'),('A','BEGIN'),('A','INSERT INTO main.m VALUES (1)'),('B','UPDATE x SET q = 100'),('A','COMMIT'),R]
two=x+[('A','CREATE TABLE t(id INTEGER PRIMARY KEY, q)'),('A','INSERT INTO t VALUES(1, 10)'),('B','BEGIN'),('B','SELECT * FROM x'),('A','BEGIN'),('A','UPDATE main.t SET q = 11'),('A','UPDATE aux.x SET q = 11'),('A','COMMIT')]
S['513 COMMIT again']=two+[('B','COMMIT'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t'),R]
S['513 ROLLBACK']=two+[('A','ROLLBACK'),('B','COMMIT'),('A','SELECT q FROM t'),R]
S['516 a temp read leaves main free']=x+[('A','CREATE TABLE t(q)'),('A','INSERT INTO t VALUES(1)'),('A','CREATE TEMP TABLE scratch(a)'),('A','BEGIN'),('A','SELECT * FROM temp.scratch'),('M','UPDATE t SET q = 100'),('A','UPDATE main.t SET q = 11'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t')]
S['516 a read of aux leaves main free']=x+[('A','CREATE TABLE t(q)'),('A','INSERT INTO t VALUES(1)'),('A','BEGIN'),R,('M','UPDATE t SET q = 100'),('A','UPDATE main.t SET q = 11'),('A','COMMIT'),('A','ROLLBACK'),('A','SELECT q FROM t')]
S['384 integrity_check of aux']=x+[('A','PRAGMA aux.integrity_check'),('B','INSERT INTO x VALUES(2, 20)'),('A','PRAGMA aux.integrity_check'),('A','PRAGMA integrity_check')]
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
