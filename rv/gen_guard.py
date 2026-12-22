"""Statements on a cold or changed attached file, for the guard against reads outside a read."""
SETUP=["CREATE TABLE t(a, b)","CREATE TABLE u(a INTEGER PRIMARY KEY, b)","CREATE TABLE v(a, b)","CREATE INDEX i ON t(a)","CREATE UNIQUE INDEX ui ON v(a)",
"CREATE TABLE par(id INTEGER PRIMARY KEY, n UNIQUE)","CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES par(id), y REFERENCES par(n) DEFERRABLE INITIALLY DEFERRED)",
"CREATE TABLE names(name)","CREATE TABLE s(id INTEGER PRIMARY KEY AUTOINCREMENT, a)","CREATE TABLE w(k PRIMARY KEY, d) WITHOUT ROWID","CREATE VIEW vw AS SELECT t.a, u.b FROM t JOIN u ON u.a = t.a",
"CREATE TRIGGER tr AFTER INSERT ON s BEGIN INSERT INTO w VALUES (new.id, new.a); END",
"WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<300) INSERT INTO t SELECT n, 'row '||n||hex(zeroblob(60)) FROM r",
"INSERT INTO t VALUES (1000, zeroblob(20000))","INSERT INTO u VALUES (1,'u1'),(2,'u2'),(3,'u3')","INSERT INTO v SELECT a, b FROM t WHERE a<20",
"INSERT INTO par VALUES (1,'one'),(2,'two')","INSERT INTO c VALUES (1,1,'one'),(2,9,'nine'),(3,NULL,NULL)","INSERT INTO names VALUES ('c'),('t')","INSERT INTO s(a) VALUES (5),(6)"]
S=[]
for q in ["optimize","optimize(0x10002)","optimize(-1)","optimize(0x1fffe)","integrity_check","quick_check","integrity_check(t)","foreign_key_check","foreign_key_check(c)","foreign_key_check(t)","table_info(t)","table_xinfo(t)","index_list(t)","index_info(i)","index_xinfo(i)","foreign_key_list(c)","table_list","page_count","freelist_count","user_version","schema_version","application_id","data_version","encoding","page_size","journal_mode","journal_mode=wal","journal_mode=delete","wal_checkpoint","wal_checkpoint(truncate)","wal_checkpoint(full)","incremental_vacuum","auto_vacuum","synchronous","cache_size=5","max_page_count","secure_delete","user_version=7","application_id=7"]:
    S+=["PRAGMA "+q,"PRAGMA p."+q]
S+=["SELECT * FROM pragma_optimize","SELECT * FROM pragma_integrity_check","SELECT * FROM pragma_quick_check","SELECT * FROM pragma_foreign_key_check","SELECT * FROM pragma_foreign_key_check('c')","SELECT * FROM pragma_foreign_key_check('c','p')",
"SELECT f.* FROM p.names n, pragma_foreign_key_check(n.name) f","SELECT f.* FROM (SELECT 'c' AS n) q, pragma_foreign_key_check(q.n) f","SELECT f.* FROM (SELECT 'c' AS n) q, pragma_foreign_key_check(q.n,'p') f","SELECT * FROM pragma_foreign_key_check('c'||'')","SELECT * FROM pragma_foreign_key_check(lower('C'))",
"SELECT m.name, f.* FROM p.sqlite_master m, pragma_foreign_key_check(m.name) f WHERE m.type='table'","SELECT m.name, x.name FROM p.sqlite_master m, pragma_table_info(m.name) x","SELECT x.name FROM (SELECT 't' AS n) q, pragma_table_info(q.n) x","SELECT x.name FROM pragma_index_info('i') x","SELECT x.* FROM pragma_index_list('t') x","SELECT x.* FROM pragma_foreign_key_list('c') x","SELECT x.* FROM pragma_table_list x WHERE x.schema='p'","SELECT * FROM pragma_page_count","SELECT * FROM pragma_freelist_count","SELECT count(*) FROM pragma_database_list",
"ANALYZE","ANALYZE p","ANALYZE p.t","ANALYZE p.i","REINDEX","REINDEX p.t","REINDEX p.i","REINDEX NOCASE","VACUUM","VACUUM p",
"SELECT count(*), sum(a) FROM p.t","SELECT min(a), max(a) FROM p.t","SELECT a, length(b) FROM p.t WHERE a=1000","SELECT * FROM p.vw","SELECT * FROM p.t JOIN main.z ON z.a=t.a","SELECT * FROM z WHERE a IN (SELECT a FROM p.t)","SELECT (SELECT b FROM p.u WHERE u.a=z.a) FROM z","SELECT a FROM z UNION SELECT a FROM p.u","WITH q AS (SELECT a FROM p.u) SELECT * FROM q","SELECT name FROM p.sqlite_master ORDER BY 1","SELECT * FROM p.sqlite_stat1 ORDER BY 1,2","SELECT * FROM p.sqlite_sequence","SELECT a, row_number() OVER (ORDER BY a) FROM p.u","SELECT * FROM tv","EXPLAIN QUERY PLAN SELECT * FROM p.u","SELECT count(*) FROM p.w","SELECT EXISTS(SELECT 1 FROM p.u WHERE a=2)",
"INSERT INTO z SELECT a, b FROM p.u","CREATE TABLE z2 AS SELECT * FROM p.u","INSERT INTO p.u(b) VALUES ('n')","INSERT INTO p.u(b) VALUES ('n') RETURNING *","INSERT INTO p.s(a) VALUES (9)","INSERT INTO p.u VALUES (1,'x') ON CONFLICT(a) DO UPDATE SET b='up'","REPLACE INTO p.v VALUES (5,'five')","UPDATE p.t SET b='x' WHERE a<5","DELETE FROM p.t WHERE a>290","DELETE FROM p.u","INSERT INTO p.c VALUES (10,1,'none')","DELETE FROM p.par","UPDATE z SET b=(SELECT b FROM p.u WHERE a=1)","INSERT INTO z VALUES (77,'tt')","DELETE FROM z",
"CREATE INDEX p.k ON t(b)","DROP INDEX p.i","CREATE TABLE p.n(a)","DROP TABLE p.v","ALTER TABLE p.t RENAME TO t9","ALTER TABLE p.t RENAME COLUMN b TO bb","ALTER TABLE p.t ADD COLUMN extra","ALTER TABLE p.v DROP COLUMN b","CREATE VIEW p.v2 AS SELECT * FROM t","CREATE TEMP VIEW tv2 AS SELECT * FROM p.u","CREATE TEMP TRIGGER tt2 AFTER INSERT ON z BEGIN INSERT INTO w VALUES (new.a, 1); END","DETACH p","BEGIN IMMEDIATE","BEGIN EXCLUSIVE","SELECT * FROM nothere","SELECT nocol FROM p.t"]
def head(jm, shut, stat, mainwal):
    l=["o> PRAGMA journal_mode="+jm]+["o> "+q for q in SETUP]+(["o> ANALYZE"] if stat else [])
    if shut: l.append("o!")
    if mainwal: l.append("PRAGMA journal_mode=WAL")
    return l+["CREATE TABLE z(a, b)","INSERT INTO z VALUES (1,'z1'),(2,'z2')","PRAGMA foreign_keys=ON","ATTACH 'DIR/p.db' AS p","CREATE TEMP VIEW tv AS SELECT * FROM p.u"]
W="o> INSERT INTO v VALUES (%d, 'other')"
D="o> CREATE INDEX IF NOT EXISTS late%d ON u(b)"
ctx={
 'plain':lambda q:[q,W%901,q,q],
 'prepared':lambda q:["p 1 "+q,W%902,"n 1","n 1"],
 'prepared-ddl':lambda q:["p 1 "+q,D%1,"n 1",W%903,"n 1"],
 'tx':lambda q:["BEGIN",q,q,"COMMIT",W%904,q],
 'tx-rollback':lambda q:["BEGIN","INSERT INTO p.u(b) VALUES ('mine')",q,"ROLLBACK",q],
 'savepoint':lambda q:["SAVEPOINT a","INSERT INTO p.u(b) VALUES ('mine')","SAVEPOINT b",q,"ROLLBACK TO b",q,"RELEASE a",q],
 'read-open':lambda q:["p 9 SELECT a FROM p.t","t 9",q,"t 9","n 9",q],
}
for jm in ['wal','delete']:
  for cn,f in ctx.items():
    for shut,stat,mw in ([(1,0,0),(1,1,0),(0,1,1)] if jm=='wal' else [(1,1,0)]):
      for q in S:
        print(f"=== {cn} {q} [{jm}{' closed' if shut else ' open'}{' stat' if stat else ''}{' mainwal' if mw else ''}]"); print('\n'.join(head(jm,shut,stat,mw)+f(q)+["SELECT count(*) FROM p.u","INSERT INTO p.u(b) VALUES ('last')","PRAGMA integrity_check"]))
