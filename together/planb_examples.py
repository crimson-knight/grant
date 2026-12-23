# planb_examples.py NAME=PROGRAM...   Every example of the 0.32.3 notes, exactly as printed there, and one neighboring case for each repair.
import sys,os,subprocess,tempfile,lib
P=dict(a.split('=',1) for a in sys.argv[1:]); N=' '.join(open(os.path.dirname(os.path.abspath(__file__))+'/notes-under-test.md').read().split()); used=[]
def X(s):
    '''The text s, which must stand in the notes.'''
    if ' '.join(s.split()) not in N: print('NOT IN THE NOTES:',s)
    used.append(s); return s.rstrip(';')
def db(*sql):
    f=tempfile.mkdtemp(prefix='ex.')+'/main.db'; r=lib.look(f,'PRAGMA user_version = 0; '+' '.join(q+';' for q in sql)) if sql else []
    if any('ERROR' in l for l in r): print('SETUP',r)
    return f
def sh(cmd,cwd):
    b=tempfile.mkdtemp(); os.symlink(os.environ['C_SHELL'],b+'/sqlite3')
    r=subprocess.run(['bash','-c',cmd],cwd=cwd,env={**os.environ,'PATH':b+':'+os.environ['PATH']},text=True,capture_output=True); return (r.stdout+r.stderr).strip().splitlines(),'exit',r.returncode
def show(t,*r): print('  ',t,*r)
def many(s,*q): return [s.run(x) for x in q]
print('=commands')
d=tempfile.mkdtemp(); os.mkdir(d+'/check'); CHECK=X('ls -l check/app.db && sqlite3 check/app.db "PRAGMA integrity_check(1000000); PRAGMA foreign_key_check;"')
r=sh(CHECK,d); show('1 no copy:',r[0][-1:],r[1:],'made a file:',os.listdir(d+'/check'))
lib.look(d+'/check/app.db','CREATE TABLE p(id INTEGER PRIMARY KEY); CREATE TABLE c(x REFERENCES p(id));'); show('1 sound:',sh(CHECK,d)[0][1:]); lib.look(d+'/check/app.db','INSERT INTO c VALUES (7);'); show('1 a lost parent:',sh(CHECK,d)[0][1:])
for x in ('ls -l app.db && sqlite3 app.db "PRAGMA encoding;"',): show(x,sh(X(x),d)[0])
lib.look(d+'/backup.db','CREATE TABLE r(x); INSERT INTO r VALUES (5);'); show('.restore',sh(X('sqlite3 app.db ".restore backup.db"'),d)[0],lib.look(d+'/app.db','SELECT * FROM r'))
for n,p in (('C',None),('0.32.2',P['v0.32.2']),('0.32.3',P['merged'])):
    print('=examples',n)
    # 2: the end of a transaction over two files beside a reader of the attached one
    for begin,end in (('BEGIN','COMMIT'),('BEGIN','END'),('SAVEPOINT s','RELEASE s'),('BEGIN IMMEDIATE','COMMIT')):
        m,q=db('CREATE TABLE t(q)','INSERT INTO t VALUES (10)'),db('CREATE TABLE u(q)','INSERT INTO u VALUES (10)'); s,b=lib.Side(m,p),lib.Side(q); many(s,f"ATTACH '{q}' AS aux"); many(b,'BEGIN','SELECT * FROM u'); many(s,begin,'UPDATE t SET q = q + 1','UPDATE aux.u SET q = q + 1')
        first=s.run(end); b.run('COMMIT'); back=s.run('ROLLBACK'); mid=(lib.look(m,'SELECT q FROM t'),lib.look(q,'SELECT q FROM u')); many(s,begin,'UPDATE t SET q = q + 1','UPDATE aux.u SET q = q + 1'); again=s.run(end)
        show('2',begin,end,first,'ROLLBACK',back,'main, attached:',*mid,'the transaction run again:',again,lib.look(m,'SELECT q FROM t'),lib.look(q,'SELECT q FROM u')); s.close(); b.close()
    m,q=db('CREATE TABLE t(q)'),db('CREATE TABLE u(q)'); s,b=lib.Side(m,p),lib.Side(q); many(s,f"ATTACH '{q}' AS aux",'CREATE TEMP TRIGGER g AFTER INSERT ON main.t BEGIN INSERT INTO u VALUES (new.q); END'); many(b,'BEGIN','SELECT * FROM u')
    first=s.run('INSERT INTO t VALUES (1)'); b.run('COMMIT'); show('2 one statement, TEMP trigger:',first,'main',lib.look(m,'SELECT * FROM t'),'attached',lib.look(q,'SELECT * FROM u')); s.close(); b.close()
    # neighboring case: the refused statement, not the end
    m,q=db('CREATE TABLE t(q)','INSERT INTO t VALUES (10)'),db('CREATE TABLE u(q)','INSERT INTO u VALUES (10)'); s,b=lib.Side(m,p),lib.Side(q); many(s,f"ATTACH '{q}' AS aux"); b.run('BEGIN IMMEDIATE'); many(s,'BEGIN'); r=s.run('UPDATE aux.u SET q = 11'); many(s,'ROLLBACK'); b.run('COMMIT'); show('2 a refused statement, then ROLLBACK and again:',r,many(s,'BEGIN','UPDATE t SET q = 11','UPDATE aux.u SET q = 11','COMMIT'),lib.look(m,'SELECT q FROM t'),lib.look(q,'SELECT q FROM u')); s.close(); b.close()
    # 7: the script of #497, with and without the row in the separate child
    T="(id INTEGER PRIMARY KEY, b UNIQUE, d REFERENCES t(b) ON DELETE %s)"
    for act in ('SET NULL','CASCADE'):
        for child in (True,False):
            s=lib.Side(db(),p); many(s,'PRAGMA foreign_keys = ON','CREATE TABLE t'+T%act,'CREATE TABLE c(x REFERENCES t(b))','INSERT INTO t VALUES (1, 1, NULL), (2, 2, NULL), (3, 3, NULL)','UPDATE t SET d = 1 WHERE id = 3',*(['INSERT INTO c VALUES (2)'] if child else []),'BEGIN','PRAGMA defer_foreign_keys = ON','CREATE TABLE t2'+T%act,'INSERT INTO t2 SELECT * FROM t','DROP TABLE t','ALTER TABLE t2 RENAME TO t')
            show('7',act,'row in c' if child else 'no row in c','COMMIT',s.run('COMMIT'),s.run('SELECT id, b, d FROM t'),'check',s.run('PRAGMA foreign_key_check')); s.close()
    s=lib.Side(db(),p); many(s,'PRAGMA foreign_keys = ON','CREATE TABLE t'+T%'SET NULL','CREATE TABLE c(x REFERENCES t(b))','INSERT INTO t VALUES (1, 1, NULL), (3, 3, 1)','INSERT INTO c VALUES (1)'); r=many(s,X('PRAGMA foreign_keys = OFF'),'BEGIN','CREATE TABLE t2'+T%'SET NULL','INSERT INTO t2 SELECT * FROM t WHERE id > 1','DROP TABLE t','ALTER TABLE t2 RENAME TO t','PRAGMA foreign_key_check','COMMIT')
    show('3 keys off, a parent not copied: the check prints',r[6],'COMMIT',r[7],'rows',s.run('SELECT * FROM t'),'keys now',s.run('PRAGMA foreign_keys')); s.close()
    # 4
    D=' DEFERRABLE INITIALLY DEFERRED'
    s=lib.Side(db(),p); many(s,'CREATE TABLE p(id INTEGER PRIMARY KEY)',f'CREATE TABLE w(d REFERENCES p(id){D})',f'CREATE TABLE z(a REFERENCES p(id){D})','PRAGMA foreign_keys = OFF','INSERT INTO w VALUES (9)','INSERT INTO z VALUES (NULL), (NULL)','PRAGMA foreign_keys = ON','BEGIN','INSERT INTO w VALUES (5)','DELETE FROM w WHERE d = 9','DROP TABLE z'); show('4 counts of 9.10:',s.run('SELECT changes(), total_changes()')); s.close()
    for name,act,put in (('NO ACTION, PRAGMA','','PRAGMA defer_foreign_keys = ON'),('NO ACTION, INITIALLY DEFERRED',D,'SELECT 1'),('RESTRICT, INITIALLY DEFERRED',' ON DELETE RESTRICT'+D,'SELECT 1')):
        s=lib.Side(db(),p); many(s,'CREATE TABLE p(id INTEGER PRIMARY KEY)',f'CREATE TABLE c(x REFERENCES p(id){act})','INSERT INTO p VALUES (1)','INSERT INTO c VALUES (1)','PRAGMA foreign_keys = ON','BEGIN',put); show('4 parent, then child,',name,many(s,'DROP TABLE p','DROP TABLE c','COMMIT')); s.close()
    for name,fix in (('nothing','SELECT 1'),('the parent key is written after the RENAME','INSERT INTO p VALUES (6)'),('the child is deleted','DELETE FROM c'),('set to NULL','UPDATE c SET x = NULL'),('set to a parent that exists','UPDATE c SET x = 7'),('set to another missing key','UPDATE c SET x = 8')):
        s=lib.Side(db(),p); many(s,'CREATE TABLE p(id INTEGER PRIMARY KEY)',f'CREATE TABLE c(x REFERENCES p(id){D})','INSERT INTO p VALUES (6)','INSERT INTO c VALUES (6)','PRAGMA foreign_keys = ON','BEGIN','CREATE TABLE np(id INTEGER PRIMARY KEY)','INSERT INTO np VALUES (7)' if 'after' in name else 'INSERT INTO np VALUES (6), (7)','DROP TABLE p','ALTER TABLE np RENAME TO p',fix); show('4 rebuilt,',name,s.run('COMMIT')); s.close()
    for end in ('COMMIT','RELEASE s'):
        for new in ('INSERT INTO p VALUES (5)','SELECT 1'):
            s=lib.Side(db(),p); many(s,'CREATE TABLE p(id INTEGER PRIMARY KEY)','CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id))','INSERT INTO c VALUES (1, 99)','PRAGMA foreign_keys = ON','BEGIN' if end=='COMMIT' else 'SAVEPOINT s','PRAGMA defer_foreign_keys = ON','INSERT INTO c VALUES (2, 5)','PRAGMA defer_foreign_keys = OFF',new); show('4 deferral ended, old row left,','new row repaired' if new[0]=='I' else 'new row waits',end,s.run(end)); s.close()
    # MINOR 1, 5
    for ddl,ref in ((X('CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))'),'REFERENCES p'),(X('CREATE TABLE p(a TEXT COLLATE NOCASE PRIMARY KEY)'),'REFERENCES p'),('CREATE TABLE p(a TEXT, PRIMARY KEY(a COLLATE NOCASE))','REFERENCES p(a)')):
        s=lib.Side(db(),p); many(s,'PRAGMA foreign_keys = ON',ddl,f'CREATE TABLE c(x TEXT {ref})',"INSERT INTO p VALUES ('A')"); show('m1',ddl[15:],ref,s.run("INSERT INTO c VALUES ('a')"),'DELETE',s.run('DELETE FROM p'),s.run('SELECT * FROM c')); s.close()
    # 6
    f=db(); s=lib.Side(f,p); many(s,X('CREATE TABLE p(a, UNIQUE(a), UNIQUE(a COLLATE NOCASE))'),"INSERT INTO p VALUES (NULL), (NULL), ('b')","INSERT INTO p VALUES ('a')","INSERT INTO p VALUES ('A')"); q=X('SELECT a, count(*) FROM p NOT INDEXED WHERE a IS NOT NULL GROUP BY a COLLATE NOCASE HAVING count(*) > 1;')
    show('6 found:',s.run(q),'without the NULL part:',s.run('SELECT a, count(*) FROM p GROUP BY a COLLATE NOCASE HAVING count(*) > 1')); s.run("DELETE FROM p WHERE a = 'A' COLLATE BINARY"); show('6 index:',s.run(X('CREATE UNIQUE INDEX p_a_nocase ON p("a" COLLATE NOCASE)')),"insert 'A'",s.run("INSERT INTO p VALUES ('A')"),'insert NULL',s.run('INSERT INTO p VALUES (NULL)'),s.run('SELECT count(*) FROM p'))
    s.close()
    # the other SQL examples
    s=lib.Side(db('CREATE TABLE users(id INTEGER PRIMARY KEY, email)'),p); show('#455',s.run(X('CREATE UNIQUE INDEX idx_email ON users("email" COLLATE NOCASE)')),s.run("INSERT INTO users VALUES (1, 'Bob@x')"),s.run("INSERT INTO users VALUES (2, 'BOB@x')")); s.close()
    q=db('CREATE TABLE far(x)','CREATE TABLE par(id INTEGER PRIMARY KEY)','CREATE TABLE orders(id, p REFERENCES par(id))','INSERT INTO orders VALUES (1, 9)'); m=db('CREATE TABLE orders(only_main)'); s=lib.Side(m,p); s.run(f"ATTACH '{q}' AS aux")
    for x in ('PRAGMA aux.table_info(orders)','PRAGMA aux.foreign_key_check(orders)','PRAGMA aux.user_version = 9'): show(x,s.run(X(x)))
    show("functions",s.run("SELECT * FROM "+X("pragma_table_info('orders', 'aux')")),s.run("SELECT * FROM "+X("pragma_foreign_key_check('orders', 'aux')")),'user_version main, aux',s.run('PRAGMA main.user_version'),lib.look(q,'PRAGMA user_version'))
    show('#356',s.run(X('CREATE VIEW aux.v')+' AS SELECT 1'),s.run(X("SELECT name, sql FROM main.sqlite_schema WHERE type = 'view'")))
    show('#548',s.run(X('CREATE VIEW w AS SELECT x FROM aux.far')),'C reads:',lib.look(m,'SELECT * FROM orders'),s.run(X('DROP VIEW main.w')),'C reads:',lib.look(m,'SELECT * FROM orders'))
    show('#548 trigger',s.run('CREATE TRIGGER g AFTER INSERT ON orders WHEN (SELECT count(*) FROM aux.far) > 0 BEGIN SELECT 1; END'),'C reads:',lib.look(m,'SELECT * FROM orders'),s.run(X('DROP TRIGGER main.g')),'C reads:',lib.look(m,'SELECT * FROM orders')); s.close()
    s=lib.Side(db(),p); show('#484',s.run(X('SELECT count(*) FROM sqlite_schema'))); s.close()
    s=lib.Side(db('CREATE TABLE docs(doc)',"INSERT INTO docs VALUES ('{\"tags\":0}')",'CREATE TABLE tags(name)',"INSERT INTO tags VALUES ('x'), ('y')",'CREATE TABLE words(word, folded COLLATE NOCASE)',"INSERT INTO words VALUES ('Cat', 'Dog')"),p)
    show('#447',s.run("SELECT "+X("json_set(doc, '$.tags', json((SELECT json_group_array(name) FROM tags)))")+' FROM docs'),'without json():',s.run("SELECT json_set(doc, '$.tags', (SELECT json_group_array(name) FROM tags)) FROM docs"))
    show('#544',[s.run('SELECT '+X('? COLLATE NOCASE IN (SELECT word FROM words UNION ALL SELECT folded FROM words)').replace('?',v)) for v in ("'cat'","'dog'","'cow'")]); show('#538',s.run('SELECT '+X("json_array(json(nullif(json(doc), 'x')))")+' FROM docs'),s.run('CREATE INDEX j ON docs('+"json_array(json(nullif(json(doc), 'x')))"+')')); s.close()
    f=db('CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b INT CHECK(b > a))','INSERT INTO t VALUES (1, 1, 2)'); s=lib.Side(f,p); show('#473',s.run(X('ALTER TABLE t DROP COLUMN a')),'INSERT',s.run('INSERT INTO t(id, b) VALUES (2, 3)'),'C',lib.look(f,'SELECT * FROM t')); s.close()
for n,p in (('C',None),('0.32.2',P['v0.32.2']),('0.32.3',P['merged'])):
    print('=round3',n)
    for keep in ('WHERE id = 2','WHERE id = 1',''):
        m,q=db('CREATE TABLE p(id INTEGER PRIMARY KEY)','INSERT INTO p VALUES (1)'),db('CREATE TABLE p(id INTEGER PRIMARY KEY)','CREATE TABLE c(x REFERENCES p(id))','INSERT INTO p VALUES (1), (2)','INSERT INTO c VALUES (1)','CREATE TRIGGER g AFTER INSERT ON c BEGIN SELECT 1; END')
        s=lib.Side(m,p); r=many(s,'PRAGMA foreign_keys = OFF',f"ATTACH '{q}' AS aux",'BEGIN','CREATE TABLE aux.new_p(id INTEGER PRIMARY KEY)','INSERT INTO aux.new_p SELECT id FROM aux.p '+keep,'DROP TABLE aux.p','ALTER TABLE aux.new_p RENAME TO p','PRAGMA foreign_key_check','PRAGMA aux.foreign_key_check','COMMIT',"SELECT name FROM sqlite_schema WHERE type = 'trigger'"); s.close()
        o=lib.Side(q,p); show('r1 aux rebuilt',keep or 'all rows','| check',r[7],'| aux check',r[8],'| COMMIT',r[9],'| triggers seen in main',r[10],'| opened by itself: check',o.run('PRAGMA foreign_key_check'),'rows',o.run('SELECT * FROM p'),'trigger',o.run("SELECT name FROM sqlite_schema WHERE type = 'trigger'")); o.close()
    s=lib.Side(db('CREATE TABLE p(id INTEGER PRIMARY KEY)','CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id))','INSERT INTO p VALUES (1), (2)','INSERT INTO c VALUES (1, 1), (9, 99)'),p)
    many(s,'PRAGMA foreign_keys = ON','BEGIN','PRAGMA defer_foreign_keys = ON','DELETE FROM p WHERE id = 1','INSERT INTO c VALUES (2, 2)','PRAGMA defer_foreign_keys = OFF'); show('r2 an old child lost its parent: COMMIT',s.run('COMMIT'),'| parent back, COMMIT',many(s,'INSERT INTO p VALUES (1)','COMMIT'),'| left',s.run('PRAGMA foreign_key_check')); s.close()
    for old_change in ('SELECT 1','UPDATE c SET x = 98 WHERE id = 9'):
        s=lib.Side(db('CREATE TABLE p(id INTEGER PRIMARY KEY)','CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES p(id))','INSERT INTO p VALUES (1)','INSERT INTO c VALUES (9, 99)'),p); many(s,'PRAGMA foreign_keys = ON','BEGIN','PRAGMA defer_foreign_keys = ON','INSERT INTO c VALUES (1, 1)',old_change,'PRAGMA defer_foreign_keys = OFF'); show('r2 only an old row lacks its parent,',old_change,'COMMIT',s.run('COMMIT')); s.close()
    m,q=db('CREATE TABLE a(n)','INSERT INTO a VALUES (10)'),db('CREATE TABLE b(n)','INSERT INTO b VALUES (10)'); s,b=lib.Side(m,p),lib.Side(q); many(s,f"ATTACH '{q}' AS aux",'CREATE TEMP TRIGGER mirror AFTER UPDATE ON main.a BEGIN UPDATE b SET n = n + 1; END'); many(b,'BEGIN','SELECT * FROM b')
    first=s.run('UPDATE a SET n = n + 1'); back=s.run('ROLLBACK'); b.run('COMMIT'); show('r4 one statement outside a transaction:',first,'ROLLBACK',back,'| files',lib.look(m,'SELECT * FROM a'),lib.look(q,'SELECT * FROM b')); s.close(); b.close()
if 'cannot rollback - no transaction is active' not in N: print('NOT IN THE NOTES: the ROLLBACK answer')
print('=used',len(used),'examples of the notes')
