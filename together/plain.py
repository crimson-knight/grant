# plain.py OLD=PROGRAM NEW=PROGRAM   Plain use with nobody else: each kind of statement once, on a file that is attached, and an app's day on one file.
# Prints first what worked in OLD as in C and no longer does in NEW.
import sys,os,shutil,tempfile,lib
root=tempfile.mkdtemp(prefix='g323.')
TABLES='''CREATE TABLE {0}(id INTEGER PRIMARY KEY, name TEXT, n INT DEFAULT 5, up TEXT GENERATED ALWAYS AS (upper(name)) VIRTUAL);
CREATE UNIQUE INDEX {0}_name ON {0}(name); CREATE INDEX {0}_n ON {0}(n) WHERE n > 1;
INSERT INTO {0}(id, name, n) VALUES (1,'ann',10),(2,'bob',20),(3,'cy',30);
CREATE TABLE {0}_kid(id INTEGER PRIMARY KEY AUTOINCREMENT, parent INT REFERENCES {0}(id) ON DELETE CASCADE, note TEXT);
INSERT INTO {0}_kid(parent, note) VALUES (1,'a'),(1,'b'),(2,'c');
CREATE TABLE {0}_wr(k TEXT PRIMARY KEY, v) WITHOUT ROWID; INSERT INTO {0}_wr VALUES ('x',1),('y',2);
CREATE TABLE {0}_empty(a, b); CREATE VIEW {0}_view AS SELECT id, name FROM {0} WHERE n >= 20;
CREATE TABLE {0}_log(what); CREATE TRIGGER {0}_ins AFTER INSERT ON {0} BEGIN INSERT INTO {0}_log VALUES ('new ' || new.name); END;'''
B='WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < {n}) '
ONE='''CREATE TABLE aux.made AS SELECT * FROM aux.a
CREATE TABLE made AS SELECT * FROM aux.a
CREATE TABLE aux.made AS SELECT * FROM m
CREATE TEMP TABLE made AS SELECT * FROM aux.a
CREATE TEMP TABLE made AS SELECT * FROM m
CREATE TABLE made AS SELECT * FROM m
CREATE TABLE IF NOT EXISTS aux.made AS SELECT m.name, a.n FROM m JOIN aux.a ON a.id = m.id
CREATE TABLE made AS WITH q AS (SELECT * FROM aux.a_view) SELECT * FROM q
CREATE TABLE made AS SELECT count(*) AS c FROM aux.a
CREATE TABLE made AS VALUES (1), (2)
CREATE TABLE aux.made(id INTEGER PRIMARY KEY, x TEXT NOT NULL CHECK(length(x) > 0), y REFERENCES a(id))
CREATE TABLE IF NOT EXISTS aux.a(x)
CREATE TEMP TABLE made(a)
CREATE INDEX aux.made ON a(name, n)
CREATE UNIQUE INDEX aux.made ON a(upper(name))
CREATE INDEX aux.made ON a(n) WHERE name > 'b'
CREATE INDEX IF NOT EXISTS aux.a_n ON a(n)
CREATE VIEW aux.made AS SELECT * FROM a
CREATE TEMP VIEW made AS SELECT a.name AS x, m.name AS y FROM aux.a JOIN main.m USING (id)
CREATE TRIGGER aux.made AFTER UPDATE ON a BEGIN INSERT INTO a_log VALUES (old.n); END
CREATE TEMP TRIGGER made AFTER INSERT ON aux.a BEGIN DELETE FROM m WHERE id = new.id; END
ALTER TABLE aux.a RENAME TO b
ALTER TABLE aux.a RENAME COLUMN n TO num
ALTER TABLE aux.a ADD COLUMN extra TEXT DEFAULT 'e'
ALTER TABLE aux.a_kid DROP COLUMN note
DROP TABLE aux.a
DROP TABLE aux.a_kid
DROP TABLE IF EXISTS aux.absent
DROP INDEX aux.a_n
DROP VIEW aux.a_view
DROP TRIGGER aux.a_ins
INSERT INTO aux.a(name, n) VALUES ('dee', 40)
INSERT INTO aux.a(id, name) VALUES (7, 'dee'), (8, 'eve') RETURNING id, up
INSERT INTO aux.a(name) SELECT name || '2' FROM m
INSERT INTO m(name) SELECT name || '2' FROM aux.a
INSERT INTO aux.a(name) SELECT name || '3' FROM aux.a
INSERT INTO aux.a_empty DEFAULT VALUES
INSERT INTO aux.a(id, name) VALUES (1, 'zed') ON CONFLICT(id) DO UPDATE SET name = excluded.name, n = n + 1
INSERT INTO aux.a(id, name) VALUES (1, 'zed') ON CONFLICT DO NOTHING
INSERT OR IGNORE INTO aux.a(id, name) VALUES (1, 'zed'), (9, 'new')
INSERT OR REPLACE INTO aux.a(id, name) VALUES (1, 'bob')
REPLACE INTO aux.a_wr VALUES ('x', 9)
INSERT INTO aux.a(id, name) VALUES (1, 'zed')
WITH q(x) AS (VALUES ('w1'), ('w2')) INSERT INTO aux.a(name) SELECT x FROM q
UPDATE aux.a SET n = n + 1
UPDATE aux.a SET name = 'q' WHERE id = 2 RETURNING *
UPDATE aux.a SET n = m.n * 2 FROM m WHERE m.id = a.id
UPDATE m SET n = (SELECT sum(n) FROM aux.a)
UPDATE aux.a SET id = id + 10
UPDATE OR REPLACE aux.a SET name = 'bob' WHERE id = 1
UPDATE aux.a SET (name, n) = (SELECT 'z', 1) WHERE id = 3
DELETE FROM aux.a WHERE id = 1
DELETE FROM aux.a
DELETE FROM aux.a_kid WHERE parent IN (SELECT id FROM m WHERE n < 15) RETURNING note
DELETE FROM m WHERE EXISTS (SELECT 1 FROM aux.a WHERE a.id = m.id AND a.n > 15)
SELECT * FROM aux.a
SELECT * FROM aux.a WHERE name = 'bob'
SELECT * FROM aux.a INDEXED BY a_name WHERE name > 'a'
SELECT * FROM aux.a_view
SELECT * FROM aux.a_wr
SELECT m.name, a.name FROM m JOIN aux.a ON a.id = m.id ORDER BY 1 DESC
SELECT m.name, k.note FROM m LEFT JOIN aux.a_kid k ON k.parent = m.id ORDER BY 1, 2
SELECT n > 15, count(*), max(name) FROM aux.a GROUP BY 1 HAVING count(*) > 0
SELECT name, row_number() OVER (ORDER BY n DESC), sum(n) OVER (ORDER BY id) FROM aux.a
SELECT name FROM m UNION SELECT note FROM aux.a_kid ORDER BY 1
SELECT name FROM aux.a EXCEPT SELECT name FROM m WHERE id = 1
WITH RECURSIVE c(i) AS (SELECT min(id) FROM aux.a UNION ALL SELECT i + 1 FROM c WHERE i < 5) SELECT * FROM c
SELECT (SELECT count(*) FROM aux.a_kid WHERE parent = m.id) FROM m
SELECT name, sql FROM aux.sqlite_schema ORDER BY name
SELECT json_group_array(name) FROM aux.a
SELECT * FROM aux.a LIMIT 1 OFFSET 1
SELECT * FROM pragma_table_info('a', 'aux')
SELECT * FROM pragma_index_list('a')
SELECT * FROM pragma_foreign_key_list('a_kid')
SELECT * FROM pragma_foreign_key_check
SELECT * FROM pragma_integrity_check
SELECT * FROM pragma_optimize
SELECT * FROM pragma_quick_check
SELECT m.name FROM sqlite_schema m, pragma_table_info(m.name) c GROUP BY 1
VALUES (1, 2), (3, 4)
EXPLAIN QUERY PLAN SELECT * FROM aux.a WHERE name = 'bob'
ANALYZE
ANALYZE aux
ANALYZE aux.a
REINDEX
REINDEX aux.a
REINDEX aux.a_name
REINDEX NOCASE
VACUUM
VACUUM aux
VACUUM aux INTO '@/copy.db'
VACUUM INTO '@/copy.db'
DETACH aux
ATTACH '@/third.db' AS third
ATTACH ':memory:' AS third
SAVEPOINT s
PRAGMA aux.integrity_check
PRAGMA integrity_check
PRAGMA aux.quick_check
PRAGMA aux.foreign_key_check
PRAGMA foreign_key_check
PRAGMA foreign_key_check(a_kid)
PRAGMA aux.table_info(a)
PRAGMA table_info(a)
PRAGMA aux.table_xinfo(a)
PRAGMA aux.index_list(a)
PRAGMA aux.index_info(a_name)
PRAGMA aux.index_xinfo(a_name)
PRAGMA aux.foreign_key_list(a_kid)
PRAGMA table_list
PRAGMA aux.table_list
PRAGMA aux.journal_mode
PRAGMA aux.journal_mode = DELETE
PRAGMA aux.journal_mode = WAL
PRAGMA journal_mode = WAL
PRAGMA journal_mode = DELETE
PRAGMA aux.wal_checkpoint
PRAGMA wal_checkpoint(TRUNCATE)
PRAGMA wal_autocheckpoint
PRAGMA aux.user_version
PRAGMA aux.user_version = 7
PRAGMA aux.application_id = 9
PRAGMA aux.schema_version
PRAGMA aux.page_count
PRAGMA aux.page_size
PRAGMA aux.freelist_count
PRAGMA aux.max_page_count
PRAGMA aux.auto_vacuum
PRAGMA aux.incremental_vacuum
PRAGMA aux.synchronous
PRAGMA aux.synchronous = OFF
PRAGMA aux.cache_size = 100
PRAGMA aux.locking_mode
PRAGMA aux.secure_delete
PRAGMA encoding
PRAGMA optimize
PRAGMA aux.optimize
PRAGMA database_list
PRAGMA foreign_keys
PRAGMA defer_foreign_keys = ON
PRAGMA busy_timeout = 100
PRAGMA query_only = ON'''.replace('@','@AT@').split('\n')
MORE=[ # several statements in one connection
['CREATE TEMP TRIGGER z AFTER INSERT ON aux.a BEGIN UPDATE m SET n = n + 1; END',"INSERT INTO aux.a(name) VALUES ('t')",'SELECT * FROM m'],
['CREATE TEMP TRIGGER z AFTER DELETE ON main.m BEGIN INSERT INTO a_log VALUES (old.name); END','DELETE FROM m','SELECT * FROM aux.a_log'],
['CREATE TEMP VIEW v AS SELECT * FROM aux.a','CREATE TEMP TRIGGER z INSTEAD OF INSERT ON v BEGIN INSERT INTO a(name) VALUES (new.name); END',"INSERT INTO v(name) VALUES ('t')",'SELECT * FROM aux.a'],
['CREATE TEMP TRIGGER z AFTER DELETE ON main.m_kid BEGIN INSERT INTO a_log VALUES (old.note); END','DELETE FROM m WHERE id = 1','DROP TABLE m','SELECT * FROM aux.a_log'],
['CREATE TEMP TABLE keep AS SELECT * FROM aux.a','DELETE FROM aux.a','INSERT INTO aux.a(id, name, n) SELECT id, name, n FROM keep','DROP TABLE keep','SELECT * FROM aux.a'],
['SAVEPOINT s','DELETE FROM aux.a','ROLLBACK TO s','CREATE TABLE aux.made AS SELECT * FROM a','RELEASE s','SELECT * FROM aux.made'],
['CREATE TABLE aux.big(x)',"INSERT INTO aux.big "+B.replace('{n}','3000')+"SELECT printf('%0200d', i) FROM c",'CREATE TABLE copy AS SELECT * FROM aux.big','CREATE TABLE aux.copy AS SELECT * FROM aux.big','DELETE FROM aux.big WHERE rowid % 2','VACUUM aux','SELECT count(*), sum(length(x)) FROM aux.big','SELECT count(*) FROM aux.copy'],
['DETACH aux',"ATTACH '@AT@/aux.db' AS aux",'CREATE TABLE made AS SELECT * FROM aux.a','DETACH aux',"ATTACH '@AT@/aux.db' AS other",'SELECT * FROM other.a','INSERT INTO other.a(name) SELECT name || 5 FROM made'],
["ATTACH '@AT@/third.db' AS third",'CREATE TABLE third.made AS SELECT * FROM aux.a','CREATE TABLE third.both AS SELECT a.name, m.n FROM aux.a JOIN m USING (id)','INSERT INTO aux.a(name) SELECT name || 6 FROM third.made','SELECT count(*) FROM third.made JOIN aux.a JOIN m'],
]
# Each kind of statement with a subquery that scans another file than the one written: into main from aux, into aux from main, into temp from main and from aux.
SCAN=[]
for to,frm in (('main.m','aux.a'),('aux.a','main.m'),('temp.k','main.m'),('temp.k','aux.a')):
    t,f=to.split('.')[1],frm.split('.')[1]; o=frm.split('.')[0]
    pre=['CREATE TEMP TABLE k(id INTEGER PRIMARY KEY, name TEXT UNIQUE, n INT DEFAULT 5)',"INSERT INTO k VALUES (1,'ann',10),(2,'bob',20),(3,'cy',30)"] if t=='k' else []
    big=f'(SELECT max(n) FROM {frm})'; lst=f'(SELECT n FROM {frm} WHERE n > 5)'; cor=f'(SELECT count(*) FROM {frm} z WHERE z.n >= {t}.n)'
    for q in (f"INSERT INTO {to}(id, name) VALUES (1, 'zed') ON CONFLICT(id) DO UPDATE SET n = {big}",
              f"INSERT INTO {to}(id, name) VALUES (1, 'zed') ON CONFLICT(id) DO UPDATE SET name = excluded.name WHERE {big} > 5",
              f"INSERT INTO {to}(id, name) SELECT id, name || 9 FROM {frm} WHERE true ON CONFLICT(id) DO UPDATE SET n = n + {big}",
              f"INSERT INTO {to}(name, n) VALUES ('sub', {big})",
              f"INSERT INTO {to}(name, n) VALUES ('sub', 1) RETURNING id, {big}",
              f"INSERT OR REPLACE INTO {to}(id, name, n) SELECT id, name, {big} FROM {frm}",
              f"INSERT OR IGNORE INTO {to}(name) SELECT name FROM {frm} UNION ALL SELECT 'x' || n FROM {frm}",
              f"WITH q AS (SELECT sum(n) AS s FROM {frm}) INSERT INTO {to}(name, n) SELECT 'cte', s FROM q",
              f"UPDATE {to} SET n = {big}",f"UPDATE {to} SET n = 0 WHERE n IN {lst}",f"UPDATE {to} SET n = {cor}",f"UPDATE {to} SET n = 1 WHERE id = 1 RETURNING {big}",
              f"UPDATE {to} SET n = z.s FROM (SELECT id, sum(n) AS s FROM {frm} GROUP BY id) z WHERE z.id = {t}.id",
              f"WITH q AS (SELECT max(n) AS b FROM {frm}) UPDATE {to} SET n = (SELECT b FROM q)",
              f"DELETE FROM {to} WHERE n IN {lst}",f"DELETE FROM {to} WHERE n = {big}",f"DELETE FROM {to} WHERE EXISTS (SELECT 1 FROM {frm} z WHERE z.n > {t}.n)",f"DELETE FROM {to} WHERE id = 2 RETURNING {big}",
              f"SELECT name, {big}, {cor} FROM {to} ORDER BY n IN {lst}, 1",f"SELECT name FROM {to} WHERE n < {big} UNION ALL SELECT name FROM {frm}",
              f"CREATE TABLE {to.split('.')[0]}.made AS SELECT name, {big} AS b FROM {to}",f"CREATE TABLE {to.split('.')[0]}.made AS SELECT * FROM {to} WHERE n IN {lst}",
              f"SELECT (SELECT group_concat(name) FROM {frm}) LIMIT (SELECT count(*) FROM {frm})"):
        SCAN.append(pre+[q,f'SELECT * FROM {to} ORDER BY id'])
    if o=='main' and t=='k':
        SCAN.append(pre+['CREATE TEMP TRIGGER z AFTER INSERT ON k BEGIN UPDATE k SET n = (SELECT max(n) FROM m) WHERE id = new.id; END',"INSERT INTO k(name) VALUES ('t')",'SELECT * FROM k'])
        SCAN.append(['CREATE TEMP TRIGGER z AFTER INSERT ON main.m BEGIN UPDATE a SET n = (SELECT max(n) FROM m) WHERE id = new.id - 3; END',"INSERT INTO m(name, n) VALUES ('t', 77)",'SELECT * FROM aux.a'])
MORE+=SCAN
DAY=['PRAGMA journal_mode = WAL','PRAGMA foreign_keys = ON','CREATE TABLE IF NOT EXISTS migrations(version INTEGER PRIMARY KEY)','BEGIN','CREATE TABLE users(id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL UNIQUE, created_at TEXT DEFAULT CURRENT_DATE)','CREATE TABLE posts(id INTEGER PRIMARY KEY, user_id INT NOT NULL REFERENCES users(id) ON DELETE CASCADE, title TEXT, body TEXT, doc TEXT)','CREATE INDEX posts_user ON posts(user_id, title)','INSERT INTO migrations VALUES (1)','COMMIT',
"INSERT INTO users(email) VALUES ('a@x.test'), ('b@x.test'), ('c@x.test') RETURNING id, email","INSERT INTO users(email) VALUES ('a@x.test')","INSERT INTO posts(user_id, title, body, doc) "+B.replace('{n}','500')+"SELECT 1 + i % 3, 'title ' || i, printf('%0300d', i), json_object('n', i) FROM c",
'SELECT id, title FROM posts ORDER BY id DESC LIMIT 5','SELECT u.email, count(*) FROM users u LEFT JOIN posts p ON p.user_id = u.id GROUP BY u.id ORDER BY 1',"SELECT id FROM posts WHERE user_id = 2 AND title >= 'title 45' ORDER BY title LIMIT 4","SELECT sum(json_extract(doc, '$.n')) FROM posts",'BEGIN',"UPDATE posts SET title = 'edited' WHERE id = 7",'SAVEPOINT s','DELETE FROM users WHERE id = 3','ROLLBACK TO s','RELEASE s','COMMIT',
'CREATE TEMP TABLE recent AS SELECT id, title FROM posts WHERE id > 490','SELECT count(*) FROM recent JOIN posts USING (id)','CREATE TEMP TABLE ids(id)','INSERT INTO ids SELECT id FROM recent','DELETE FROM posts WHERE id IN (SELECT id FROM ids)','DROP TABLE recent',
'BEGIN','ALTER TABLE users ADD COLUMN name TEXT','UPDATE users SET name = substr(email, 1, 1)','ALTER TABLE posts RENAME COLUMN body TO content','ALTER TABLE posts DROP COLUMN doc','CREATE TABLE archive AS SELECT * FROM posts WHERE id < 50','CREATE VIEW titles AS SELECT u.name, p.title FROM users u JOIN posts p ON p.user_id = u.id','INSERT INTO migrations VALUES (2)','COMMIT',
'SELECT * FROM titles ORDER BY 2, 1 LIMIT 3',"INSERT INTO users(id, email, name) VALUES (1, 'a@x.test', 'new') ON CONFLICT(email) DO UPDATE SET name = excluded.name",'DELETE FROM users WHERE id = 3','PRAGMA foreign_key_check','ANALYZE','PRAGMA optimize',"VACUUM INTO '@AT@/copy.db'",'PRAGMA wal_checkpoint(TRUNCATE)','VACUUM','REINDEX','PRAGMA integrity_check','SELECT count(*), max(length(content)) FROM posts','PRAGMA journal_mode = DELETE','PRAGMA journal_mode = WAL','DROP VIEW titles','DROP TABLE posts','SELECT name FROM sqlite_schema ORDER BY 1']
templates={}
for mode in ('wal','delete'):
    d=f'{root}/t-{mode}'; os.mkdir(d); templates[mode]=d
    for f,t in (('main.db','m'),('aux.db','a')): lib.look(f'{d}/{f}',f"PRAGMA encoding = '{os.environ.get('PLAIN_ENCODING','UTF-8')}'; PRAGMA journal_mode = {mode};"+TABLES.format(t))
count=0
def one(program,mode,script,shared,attach=True):
    global count; count+=1; d=f'{root}/{count}'; shutil.copytree(templates[mode],d) if attach else os.mkdir(d)
    idle=None
    if shared: idle=lib.Side(d+'/aux.db'); idle.run('SELECT count(*) FROM a')
    s=lib.Side(d+'/main.db',program); s.run(f"ATTACH '{d}/aux.db' AS aux") if attach else 0; s.run('PRAGMA foreign_keys = ON')
    def clean(x):
        x=[l.replace(d,'@').replace('/private@','@') for l in x]; e=[l for l in x if l.startswith('ERROR')]; return e[:1] or x
    out=[(q,clean(s.run(q.replace('@AT@',d)))) for q in script]; s.close()
    if idle: idle.close()
    for f in ('main.db','aux.db','third.db','copy.db'):
        p=f'{d}/{f}'
        if os.path.exists(p): out.append((f'file {f}',lib.look(p,'PRAGMA integrity_check; PRAGMA foreign_key_check; PRAGMA user_version;')+[l for t in lib.look(p,"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_stat%' ORDER BY name;") for l in [t+':']+sorted(lib.look(p,f'SELECT * FROM "{t}";'))]+sorted(lib.look(p,'SELECT type, name, sql FROM sqlite_schema;'))))
        elif f=='copy.db': out.append(('file copy.db',['none']))
    shutil.rmtree(d,ignore_errors=True); return out
if __name__=='__main__':
    (on,old),(nn,new)=[a.split('=',1) for a in sys.argv[1:3]]; groups={'STOPPED WORKING':[],'changed, other than C':[],'as before, other than C':[],'now as C':[]}; total=0; wrong=set()
    cases=[(f'{mode}{" idle reader" if sh else ""} {how}',mode,pre+s+post,sh,True) for mode,sh in (('wal',False),('wal',True),('delete',False)) for how,pre,post in (('alone',[],[]),('in BEGIN',['BEGIN'],['COMMIT']),('after a read',['SELECT count(*) FROM aux.a'],['SELECT count(*) FROM aux.a_kid'])) for s in [[q] for q in ONE]+MORE]
    cases.append(("an app's day",'wal',DAY,False,False))
    for label,mode,script,shared,attach in cases:
        total+=1; c,o,n=(one(p,mode,script,shared,attach) for p in (None,old,new))
        for (q,a),(_,b),(_,x) in zip(c,o,n):
            if a==b==x: continue
            g='STOPPED WORKING' if a==b else 'now as C' if a==x else 'as before, other than C' if b==x else 'changed, other than C'
            groups[g].append(f'{label} | {" ; ".join(script)[:150] if attach else ""} | {q[:110]} | C {str(a)[:200]} | {on} {str(b)[:200]} | {nn} {str(x)[:200]}')
    for g,l in groups.items():
        print(f'== {g}: {len(l)}'); [print('  ',x) for x in (l if g!='as before, other than C' and g!='now as C' else l[:150])]
    print(f'plain: {total} scripts')
