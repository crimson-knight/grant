# planb_checks.py NAME=PROGRAM...   What the corrected notes of 0.32.3 claim, tried on the release commit beside C.
import sys,tempfile,lib
P=dict(a.split('=',1) for a in sys.argv[1:]); old,new=P['v0.32.1'],P['merged']
def fresh(): d=tempfile.mkdtemp(prefix='pb.'); return d+'/main.db',d+'/q.db'
def show(t,*r): print('  ',t,*r)
for n,p in (('C',None),('0.32.2',P['v0.32.2']),('0.32.3',new)):
    print('=planb',n)
    m,q=fresh(); lib.look(m,'CREATE TABLE a(id INTEGER PRIMARY KEY); CREATE TABLE c(x REFERENCES a(id), y); CREATE INDEX in_main ON c(x);'); lib.look(q,'CREATE TABLE b(id INTEGER PRIMARY KEY); CREATE TABLE c(x, y REFERENCES b(id)); CREATE INDEX in_q ON c(y);')
    s=lib.Side(m,p); s.run(f"ATTACH '{q}' AS q")
    for x in ('index_list','foreign_key_list','page_count','schema_version','freelist_count'): show('#263',x,s.run(f'PRAGMA q.{x}(c)' if 'list' in x else f'PRAGMA q.{x}'))
    s.run('CREATE TEMP TABLE c(z)'); show('#263 TEMP first',s.run('PRAGMA main.index_list(c)'),s.run('PRAGMA q.table_info(c)'),"function",s.run("SELECT * FROM pragma_foreign_key_check('c','q')")); s.close()
    s=lib.Side(m,p); s.run(f"ATTACH '{q}' AS q"); show('#356',s.run('CREATE VIEW q.v AS SELECT 1'),'main',s.run("SELECT name FROM main.sqlite_schema WHERE type='view'"),'q',s.run("SELECT name FROM q.sqlite_schema WHERE type='view'")); s.close()
    m,q=fresh(); s=lib.Side(m,p); s.run('CREATE TABLE p(a, UNIQUE(a), UNIQUE(a COLLATE NOCASE))'); show('#396',s.run("INSERT INTO p VALUES ('a')"),s.run("INSERT INTO p VALUES ('A')"),'duplicates',s.run('SELECT a, count(*) FROM p GROUP BY a COLLATE NOCASE HAVING count(*) > 1'))
    show('#396 separate index refused',s.run('CREATE UNIQUE INDEX second ON p("a" COLLATE NOCASE)')); s.run("DELETE FROM p WHERE a = 'A' COLLATE BINARY"); show('#396 after the repair',s.run('CREATE UNIQUE INDEX second ON p("a" COLLATE NOCASE)'),s.run("INSERT INTO p VALUES ('A')")); s.close()
    for how in ('COMMIT','ROLLBACK'):
        m,q=fresh()
        for f in (m,q): lib.look(f,'CREATE TABLE t(p INTEGER PRIMARY KEY, q); INSERT INTO t VALUES (1, 10);')
        s,b=lib.Side(m,p),lib.Side(q); s.run(f"ATTACH '{q}' AS aux"); b.run('BEGIN'); b.run('SELECT * FROM t'); s.run('BEGIN IMMEDIATE'); s.run('UPDATE main.t SET q = 11'); s.run('UPDATE aux.t SET q = 11')
        first=s.run('COMMIT'); b.run('COMMIT'); show('#513 BEGIN IMMEDIATE,',how,'after',first,s.run(how),'main',lib.look(m,'SELECT q FROM t'),'aux',lib.look(q,'SELECT q FROM t')); s.close(); b.close()
    m,q=fresh(); s=lib.Side(m,p); [s.run(x) for x in ('PRAGMA foreign_keys = ON','CREATE TABLE p(a UNIQUE)','CREATE TABLE c(y REFERENCES p(a) ON DELETE CASCADE)','CREATE TRIGGER g AFTER DELETE ON c BEGIN INSERT INTO missing VALUES (1); END','INSERT INTO p VALUES (1)')]
    show('#465 no child row',s.run('DROP TABLE p'),s.run("SELECT name FROM sqlite_schema WHERE type='table'")); s.close()
    m,q=fresh(); s=lib.Side(m,p); [s.run(x) for x in ('PRAGMA foreign_keys = ON',)]
    for t,ddl in (('index only','CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))'),('column','CREATE TABLE p(a TEXT COLLATE NOCASE, PRIMARY KEY(a))')):
        [s.run(x) for x in ('DROP TABLE IF EXISTS c','DROP TABLE IF EXISTS p',ddl,'CREATE TABLE c(x TEXT REFERENCES p)',"INSERT INTO p VALUES ('A')","INSERT INTO c VALUES ('a')")]; show('#413 NOCASE on the',t,s.run('DELETE FROM p'),s.run('SELECT * FROM c'))
    s.close()
    m,q=fresh(); s=lib.Side(m,p); [s.run(x) for x in ('CREATE TABLE p(id INTEGER PRIMARY KEY)','CREATE TABLE c(x REFERENCES p(id))','INSERT INTO p VALUES (1)','INSERT INTO c VALUES (1)','PRAGMA foreign_keys = ON','BEGIN','PRAGMA defer_foreign_keys = ON')]; show('#355 parent, then child',s.run('DROP TABLE p'),s.run('DROP TABLE c'),s.run('COMMIT')); s.close()
    m,q=fresh(); s=lib.Side(m,p); [s.run(x) for x in ('CREATE TABLE t(a, b)','INSERT INTO t VALUES (1, 2)','SELECT * FROM t','BEGIN','ALTER TABLE t ADD COLUMN w DEFAULT 9')]; show('#373 the same SELECT',s.run('SELECT * FROM t'),'other text',s.run('SELECT *  FROM t'),s.run('COMMIT'),'after COMMIT',s.run('SELECT * FROM t'))
    s.close()
# Sections 7 and 8 of the 0.32.2 page: REINDEX in Grant 0.32.3 on files that 0.32.1 wrote.
print('=repairs')
m,_=fresh(); s=lib.Side(m,old); [s.run(x) for x in ("CREATE TABLE users(id INTEGER PRIMARY KEY, email, name)","CREATE INDEX idx_email ON users('email')","INSERT INTO users VALUES (1,'b@x','b'),(2,'a@x','a')")]; s.close()
show('7 before, C',lib.look(m,'PRAGMA integrity_check')); s=lib.Side(m,new); show('7 found',s.run("SELECT id FROM users WHERE email = 'a@x'"),'REINDEX',s.run('REINDEX idx_email'),'found',s.run("SELECT id FROM users WHERE email = 'a@x'"),s.run('DELETE FROM users WHERE id = 1')); s.close(); show('7 after, C',lib.look(m,'PRAGMA integrity_check'))
m,_=fresh(); s=lib.Side(m,old); [s.run(x) for x in ("CREATE TABLE users(id INTEGER PRIMARY KEY, email)","CREATE INDEX idx_email ON users((email COLLATE NOCASE))","INSERT INTO users VALUES (1,'b@x'),(2,'A@x'),(3,'a@y'),(4,'B@y')")]; s.close()
show('8 before, C',lib.look(m,'PRAGMA integrity_check'),'C REINDEX',lib.look(m,'REINDEX')); s=lib.Side(m,new); show('8 DELETE after C REINDEX',s.run('BEGIN'),s.run('DELETE FROM users WHERE id = 2'),s.run('ROLLBACK'),'REINDEX in Grant',s.run('REINDEX idx_email'),'DELETE',s.run('DELETE FROM users WHERE id = 2'),s.run('SELECT id FROM users ORDER BY id')); s.close()
