# three.py NAME=PROGRAM...   ALTER TABLE beside a view on an attached table; PRAGMA aux.journal_mode = WAL; CREATE of a name that exists while the file is locked.
import sys,tempfile,lib
P=[('C',None)]+[tuple(a.split('=',1)) for a in sys.argv[1:]]
def case(title,mode,setup_m,setup_q,steps):
    res=[]
    for n,p in P:
        d=tempfile.mkdtemp(prefix='g3.'); m,q=d+'/main.db',d+'/q.db'
        lib.look(m,f'PRAGMA journal_mode={mode[0]};'+setup_m); lib.look(q,f'PRAGMA journal_mode={mode[1]};'+setup_q)
        S={}; out=[]
        for who,sql in steps:
            sql=sql.replace('@Q',q)
            if sql=='CLOSE': S.pop(who).close(); continue
            if who not in S: S[who]=lib.Side(q if who=='B' else m,p if who=='A' else None)
            out.append((who+' '+sql.replace(q,'q.db'),S[who].run(sql)))
        for s in S.values(): s.close()
        for f in (m,q): out.append(('file '+f[-7:],lib.look(f,'PRAGMA integrity_check; SELECT type, name, sql FROM sqlite_schema ORDER BY name;')+(lib.look(f,'SELECT * FROM far;') if f==q else [])))
        res.append((n,out))
    print('=3',title,mode)
    for n,out in res[1:]:
        diff=[(a,x,y) for (a,x),(_,y) in zip(res[0][1],out) if x!=y]
        print(f'   {n}:','same' if not diff else ''); [print('       ',a[:120],'| C',str(x)[:300],'| Grant',str(y)[:300]) for a,x,y in diff]
        if n=='v0.32.2' and not diff: print('        C and Grant:',[x for x in out if x[0][0]=='A'][-3:])
M="CREATE TABLE t(a, b); INSERT INTO t VALUES(1, 2); CREATE TABLE u(z);"; F='CREATE TABLE far(x); INSERT INTO far VALUES(7);'; V=M+'CREATE VIEW v AS SELECT x FROM far;'
at=[('A',"ATTACH '@Q' AS aux")]
for mode in (('delete','delete'),('wal','wal'),('wal','delete')):
    for alter in ('ALTER TABLE t RENAME TO t2','ALTER TABLE t RENAME COLUMN a TO c','ALTER TABLE t ADD COLUMN d','ALTER TABLE t DROP COLUMN b'):
        case('1 attached: '+alter,mode,V,F,at+[('A',alter),('A','SELECT * FROM u')])
        case('1 attached and read before: '+alter,mode,V,F,at+[('A','SELECT x FROM aux.far'),('A',alter),('A','SELECT * FROM u')])
        case('1 not attached: '+alter,mode,V,F,[('A',alter),('A','SELECT * FROM u')])
        case('1 in a transaction: '+alter,mode,V,F,at+[('A','BEGIN'),('A',"INSERT INTO u VALUES(5)"),('A',alter),('A','INSERT INTO u VALUES(6)'),('A','COMMIT'),('A','SELECT * FROM u')])
    case('1 way around: drop the view, ALTER, create it',mode,V,F,at+[('A','DROP VIEW v'),('A','ALTER TABLE t RENAME TO t2'),('A','CREATE VIEW v AS SELECT x FROM far'),('A','SELECT * FROM t2')])
    case('1 view names aux.far',mode,M,F,at+[('A','CREATE VIEW w AS SELECT x FROM aux.far'),('A','ALTER TABLE t RENAME TO t2')])
read=[('A','BEGIN'),('A','SELECT x FROM aux.far'),('B','INSERT INTO far VALUES(8)'),('A','SELECT x FROM aux.far'),('A','COMMIT'),('A','SELECT x FROM aux.far'),('B','INSERT INTO far VALUES(9)'),('A','SELECT x FROM aux.far')]
setw=[('A','PRAGMA aux.journal_mode = WAL'),('A','PRAGMA aux.journal_mode')]
for mode in (('delete','delete'),('wal','delete')):
    case('2 A sets WAL on aux, reads in a transaction, B writes',mode,M,F,at+setw+read)
    case('2 A reads, sets WAL, reads in a transaction, B writes',mode,M,F,at+[('A','SELECT x FROM aux.far')]+setw+read)
    case('2 A sets WAL, writes, then reads in a transaction, B writes',mode,M,F,at+setw+[('A','INSERT INTO aux.far VALUES(1)')]+read)
    case('2 way around: DETACH and ATTACH after setting WAL',mode,M,F,at+setw+[('A','DETACH aux')]+at+read)
    case('2 way around: B sets WAL, A attaches again',mode,M,F,at+[('A','DETACH aux'),('B','PRAGMA journal_mode = WAL')]+at+read)
    case('2 B sets WAL while A has it attached',mode,M,F,at+[('A','SELECT x FROM aux.far'),('B','PRAGMA journal_mode = WAL')]+read)
    case('2 already WAL when A attaches',(mode[0],'wal'),M,F,at+read)
    case('2 A writes in the transaction, B reads and writes',mode,M,F,at+setw+[('A','BEGIN'),('A','INSERT INTO aux.far VALUES(3)'),('B','SELECT x FROM far'),('B','INSERT INTO far VALUES(4)'),('A','COMMIT'),('B','SELECT x FROM far'),('A','SELECT x FROM aux.far')])
main=[('A','PRAGMA journal_mode = WAL'),('A','BEGIN'),('A','SELECT * FROM t'),('D','INSERT INTO t VALUES(3, 4)'),('A','SELECT * FROM t'),('A','COMMIT'),('A','SELECT * FROM t')]
case('2 the same for the main file',('delete','delete'),M,F,main)
E1=M+'CREATE VIEW v1 AS SELECT 1; CREATE INDEX i1 ON t(a); CREATE TRIGGER g1 AFTER INSERT ON t BEGIN SELECT 1; END;'
for mode in (('delete','delete'),('wal','delete')):
    for sql in ('CREATE VIEW v1 AS SELECT 2','CREATE VIEW IF NOT EXISTS v1 AS SELECT 2','CREATE VIEW t AS SELECT 2','CREATE TABLE t(q)','CREATE TABLE IF NOT EXISTS t(q)','CREATE TABLE v1(q)','CREATE INDEX i1 ON t(b)','CREATE INDEX IF NOT EXISTS i1 ON t(b)','CREATE TRIGGER g1 AFTER INSERT ON t BEGIN SELECT 2; END','CREATE TRIGGER IF NOT EXISTS g1 AFTER INSERT ON t BEGIN SELECT 2; END','CREATE TABLE t AS SELECT 1','DROP VIEW nothing','DROP TABLE nothing','DROP VIEW IF EXISTS nothing','DROP TABLE IF EXISTS nothing','DROP INDEX nothing','ALTER TABLE nothing ADD COLUMN x','CREATE VIEW fresh AS SELECT 2'):
        case('3 locked: '+sql,mode,E1,F,[('D','BEGIN IMMEDIATE'),('D','INSERT INTO u VALUES(1)'),('A','SELECT * FROM u'),('A',sql),('D','COMMIT'),('A',sql)])
