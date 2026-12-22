# four.py NAME=PROGRAM...   After three.py: which statements meet the internal error, views and triggers that name another file, what aux.journal_mode changes, names that do not exist while the file is locked.
import sys,tempfile,time,lib
P=[('C',None)]+[tuple(a.split('=',1)) for a in sys.argv[1:]]
first=lambda x:[l for l in x if not l.startswith('  ')]
def case(title,setup_m,setup_q,steps,mode='delete',extra=()):
    print('=4',title)
    for n,p in P:
        d=tempfile.mkdtemp(prefix='g4.'); m,q=d+'/main.db',d+'/q.db'
        lib.look(m,f'PRAGMA journal_mode={mode};'+setup_m); lib.look(q,f'PRAGMA journal_mode={mode};'+setup_q); S={}
        for who,sql in steps:
            sql=sql.replace('@Q',q)
            if sql=='CLOSE': S.pop(who).close(); continue
            if who=='LOOK': print(f'   {n}: file {sql}:',first(lib.look(m if sql.startswith('main') else q,sql.split(': ',1)[1]+';'))); continue
            if who not in S: S[who]=lib.Side(m,p if who=='A' else None)
            t=time.time(); r=first(S[who].run(sql)); t=time.time()-t
            if not sql.startswith('ATTACH') or r: print(f'   {n}: {who} {sql[:100].replace(q,"q.db")} ->',str(r)[:230]+(f' after {t:.1f} s' if t>.8 else ''))
        for s in S.values(): s.close()
M='CREATE TABLE t(a, b); INSERT INTO t VALUES(1, 2); CREATE INDEX ti ON t(a); CREATE TABLE u(z);'; F='CREATE TABLE far(x); INSERT INTO far VALUES(7);'; at=('A',"ATTACH '@Q' AS aux")
V=M+'CREATE VIEW v AS SELECT x FROM far;'; G=M+'CREATE TRIGGER g AFTER INSERT ON u BEGIN INSERT INTO far VALUES(new.z); END;'
all_=['SELECT * FROM v','PRAGMA table_list','PRAGMA integrity_check','ANALYZE','PRAGMA optimize','REINDEX','CREATE INDEX i2 ON t(b)','DROP INDEX i2','CREATE TABLE n(x)','ALTER TABLE n RENAME TO n2','DROP TABLE n2','CREATE VIEW v2 AS SELECT * FROM v','VACUUM','INSERT INTO u VALUES(3)','SELECT name FROM sqlite_schema ORDER BY name']
case('view v on far: other statements',V,F,[at]+[('A',x) for x in all_])
for v in ('far','aux.far'):
    for alter in ('ALTER TABLE t RENAME TO t2','ALTER TABLE t RENAME COLUMN a TO c','ALTER TABLE t DROP COLUMN b','ALTER TABLE aux.far RENAME TO far2','ALTER TABLE aux.far RENAME COLUMN x TO y'):
        for mode in ('delete','wal'): case(f'view in the attached file on {v}, {mode}: {alter}',M,F+f'CREATE VIEW v AS SELECT x FROM far;' if v=='far' else F,[at]+([] if v=='far' else [('A','CREATE VIEW aux.v AS SELECT x FROM aux.far')])+[('A',alter),('LOOK','main: SELECT sql FROM sqlite_schema'),('LOOK','q: SELECT sql FROM sqlite_schema')],mode)
case('trigger on far: ALTER and the rest',G,F,[at,('A','ALTER TABLE t RENAME TO t2'),('A','ALTER TABLE t RENAME COLUMN a TO c'),('A','ALTER TABLE t DROP COLUMN b'),('A','INSERT INTO u VALUES(3)'),('LOOK','q: SELECT * FROM far')])
case('view on a TEMP table',M+'CREATE VIEW v AS SELECT x FROM only_temp;',F,[('A','CREATE TEMP TABLE only_temp(x)'),('A','ALTER TABLE t RENAME TO t2')])
case('view v on far: DETACH, ALTER',V,F,[at,('A','DETACH aux'),('A','ALTER TABLE t RENAME TO t2')])
case('RENAME of the attached table itself',V,F,[at,('A','ALTER TABLE aux.far RENAME TO far2'),('A','ALTER TABLE aux.far RENAME COLUMN x TO y')])
W='CREATE VIEW w AS SELECT x FROM aux.far'; T='CREATE TRIGGER g AFTER INSERT ON u BEGIN INSERT INTO aux.far VALUES(new.z); END'; T2='CREATE TRIGGER g AFTER INSERT ON u WHEN (SELECT count(*) FROM aux.far) > 0 BEGIN SELECT 1; END'
for name,sql in (('view',W),('trigger body',T),('trigger subquery',T2)):
    k='VIEW w' if name=='view' else 'TRIGGER g'
    case(f'{name} that names aux',M,F,[at,('A',sql),('LOOK','main: SELECT count(*) FROM t'),('A','CLOSE'),('A','SELECT count(*) FROM t'),('A','INSERT INTO u VALUES(5)'),at,('A','SELECT * FROM w' if name=='view' else 'INSERT INTO u VALUES(6)'),('A','DROP '+k),('LOOK','main: PRAGMA integrity_check'),('LOOK','main: SELECT count(*) FROM t')])
J=[('LOOK','main: PRAGMA journal_mode'),('LOOK','q: PRAGMA journal_mode')]
case('PRAGMA aux.journal_mode = WAL',M,F,[at,('A','PRAGMA aux.journal_mode'),('A','PRAGMA aux.journal_mode = WAL'),('A','PRAGMA aux.journal_mode'),('A','PRAGMA main.journal_mode'),('A','CLOSE')]+J)
case('PRAGMA aux.journal_mode = DELETE, both WAL before',M,F,[at,('A','PRAGMA aux.journal_mode = DELETE'),('A','CLOSE')]+J,'wal')
case('PRAGMA journal_mode = WAL, no name',M,F,[at,('A','PRAGMA journal_mode = WAL'),('A','CLOSE')]+J)
L=[('D','BEGIN IMMEDIATE'),('D','INSERT INTO u VALUES(1)')]
for sql in ('DROP TABLE absent','DROP VIEW absent','DROP INDEX absent','DROP TRIGGER absent','ALTER TABLE absent ADD COLUMN x','ALTER TABLE t RENAME COLUMN absent TO x','CREATE INDEX n1 ON absent(a)','CREATE INDEX n1 ON t(absent)','CREATE TRIGGER n1 AFTER INSERT ON absent BEGIN SELECT 1; END','DROP TABLE IF EXISTS absent','CREATE TABLE t(q)','INSERT INTO absent VALUES(1)'):
    for mode in ('delete','wal'): case(f'locked, {mode}: {sql}',M,F,[('A','SELECT count(*) FROM u')]+L+[('A',sql),('D','COMMIT'),('A',sql)],mode)
case('locked, with busy_timeout 1500',M,F,[('A','PRAGMA busy_timeout = 1500')]+L+[('A','CREATE TABLE t(q)'),('D','COMMIT')])
