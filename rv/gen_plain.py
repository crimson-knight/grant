"""gen_plain.py : every kind of statement Grant accepts, once, in its plainest form, with one attached file p and no other connection.
Each runs first after ATTACH; then again after it, prepared, and in a transaction."""
P = ["CREATE TABLE t(a, b)", "CREATE INDEX i ON t(a)", "CREATE TABLE u(a INTEGER PRIMARY KEY, b UNIQUE)", "CREATE TABLE v(a, b)", "CREATE TABLE w(k PRIMARY KEY, d) WITHOUT ROWID", "CREATE TABLE s(id INTEGER PRIMARY KEY AUTOINCREMENT, a)", "CREATE TABLE g(a, b AS (a + 1), c AS (a * 2) STORED)", "CREATE TABLE ck(a CHECK (a > 0), b DEFAULT 7)",
     "CREATE TABLE par(id INTEGER PRIMARY KEY)", "CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES par(id) ON DELETE CASCADE)", "CREATE INDEX pi ON v(b) WHERE a > 1", "CREATE INDEX ei ON v(a + 1)", "CREATE VIEW vw AS SELECT t.a, u.b FROM t JOIN u ON u.a = t.a",
     "CREATE TRIGGER tr AFTER INSERT ON s BEGIN INSERT INTO w VALUES (new.id, new.a); END", "CREATE TRIGGER iv INSTEAD OF INSERT ON vw BEGIN INSERT INTO v VALUES (new.a, new.b); END",
     "INSERT INTO t VALUES (1, 'one'), (2, 'two'), (3, 'three')", "INSERT INTO u VALUES (1, 'u1'), (2, 'u2'), (3, 'u3')", "INSERT INTO v VALUES (1, 'v1'), (2, 'v2')", "INSERT INTO w VALUES ('k', 'd')", "INSERT INTO s(a) VALUES (5)", "INSERT INTO g(a) VALUES (1), (2)", "INSERT INTO ck(a) VALUES (1)", "INSERT INTO par VALUES (1), (2)", "INSERT INTO c VALUES (1, 1), (2, 9)"]
M = ["CREATE TABLE z(a, b)", "INSERT INTO z VALUES (1, 'z1'), (2, 'z2')", "CREATE TABLE mu(a INTEGER PRIMARY KEY, b)", "INSERT INTO mu VALUES (1, 'm1')", "CREATE TEMP TABLE tu(a INTEGER PRIMARY KEY, b)", "INSERT INTO tu VALUES (1, 'tu1'), (2, 'tu2')"]
S = """SELECT * FROM p.t
SELECT * FROM t
SELECT b FROM p.t WHERE a = 2
SELECT b FROM p.u WHERE a = 2
SELECT a FROM p.u WHERE b = 'u2'
SELECT rowid, * FROM p.t WHERE rowid = 2
SELECT * FROM p.w
SELECT * FROM p.g
SELECT * FROM p.vw
SELECT * FROM vw
SELECT * FROM (SELECT a FROM p.t)
SELECT DISTINCT b FROM p.t
SELECT count(*) FROM p.t
SELECT max(a) FROM p.t
SELECT a, count(*) FROM p.t GROUP BY a HAVING a > 1
SELECT * FROM p.t ORDER BY b DESC LIMIT 2 OFFSET 1
SELECT z.a, t.b FROM z JOIN p.t t ON t.a = z.a
SELECT * FROM z LEFT JOIN p.t t ON t.a = z.a
SELECT * FROM z NATURAL JOIN p.t
SELECT * FROM z CROSS JOIN p.u
SELECT a FROM z WHERE a IN (SELECT a FROM p.t)
SELECT a FROM z WHERE a IN p.par
SELECT a FROM z WHERE EXISTS (SELECT 1 FROM p.t WHERE p.t.a = z.a)
SELECT (SELECT b FROM p.t WHERE a = 1)
SELECT a FROM z UNION SELECT a FROM p.t
SELECT a FROM z UNION ALL SELECT a FROM p.t
SELECT a FROM z EXCEPT SELECT a FROM p.t
SELECT a FROM z INTERSECT SELECT a FROM p.t
WITH x AS (SELECT a FROM p.t) SELECT * FROM x
WITH RECURSIVE x(n) AS (SELECT min(a) FROM p.t UNION ALL SELECT n + 1 FROM x WHERE n < 4) SELECT * FROM x
VALUES (1), ((SELECT count(*) FROM p.t))
SELECT 1 ORDER BY (SELECT a FROM p.t LIMIT 1)
SELECT 1 LIMIT (SELECT count(*) FROM p.t)
SELECT CASE WHEN (SELECT count(*) FROM p.t) > 2 THEN 'many' END
SELECT * FROM json_each((SELECT json_group_array(a) FROM p.t))
SELECT * FROM p.t INDEXED BY i WHERE a = 1
SELECT * FROM p.v NOT INDEXED WHERE a = 1
SELECT name FROM p.sqlite_master
SELECT name FROM p.sqlite_schema WHERE type = 'index'
SELECT * FROM p.sqlite_sequence
SELECT sum(length(b)) FROM p.t, z
INSERT INTO p.t VALUES (4, 'four')
INSERT INTO p.t(a) VALUES (4)
INSERT INTO p.t DEFAULT VALUES
INSERT INTO p.ck DEFAULT VALUES
INSERT INTO p.t SELECT * FROM z
INSERT INTO p.t SELECT * FROM p.v
INSERT INTO z SELECT * FROM p.t
INSERT INTO z VALUES (3, (SELECT b FROM p.t WHERE a = 1))
INSERT INTO z VALUES (3, 'x') RETURNING (SELECT count(*) FROM p.t)
INSERT OR REPLACE INTO p.u VALUES (1, 'again')
REPLACE INTO p.u VALUES (1, 'again')
INSERT OR IGNORE INTO p.u VALUES (1, 'again')
INSERT INTO p.u VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = excluded.b
INSERT INTO mu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT b FROM p.u WHERE a = 1)
INSERT INTO p.u VALUES (1, 'n') ON CONFLICT DO NOTHING
INSERT INTO p.t VALUES (5, 'five') RETURNING a, b
INSERT INTO p.s(a) VALUES (6)
INSERT INTO p.w VALUES ('k2', 'd2')
INSERT INTO p.g(a) VALUES (9)
INSERT INTO p.vw VALUES (8, 'eight')
INSERT INTO p.c VALUES (3, 1)
INSERT INTO p.c VALUES (4, 77)
WITH x AS (SELECT 9 AS a) INSERT INTO p.t SELECT a, a FROM x
WITH x AS (SELECT a FROM p.t) INSERT INTO z SELECT a, a FROM x
UPDATE p.t SET b = 'n'
UPDATE p.t SET b = 'n' WHERE a = 1
UPDATE p.u SET a = a + 10
UPDATE z SET b = (SELECT b FROM p.t WHERE p.t.a = z.a)
UPDATE z SET b = t.b FROM p.t t WHERE t.a = z.a
UPDATE p.t SET b = z.b FROM z WHERE z.a = p.t.a
UPDATE z SET b = 1 WHERE a IN (SELECT a FROM p.t)
UPDATE p.t SET b = 'r' WHERE a = 1 RETURNING *
UPDATE OR REPLACE p.u SET b = 'u1' WHERE a = 2
UPDATE p.par SET id = 5 WHERE id = 2
DELETE FROM p.t
DELETE FROM p.t WHERE a = 1
DELETE FROM p.u WHERE a = 1 RETURNING b
DELETE FROM z WHERE a IN (SELECT a FROM p.t)
DELETE FROM p.t WHERE a IN (SELECT a FROM z)
DELETE FROM p.par WHERE id = 1
CREATE TABLE p.n(a, b)
CREATE TABLE p.n(a INTEGER PRIMARY KEY, b UNIQUE)
CREATE TABLE IF NOT EXISTS p.t(a)
CREATE TABLE n AS SELECT * FROM p.t
CREATE TABLE n AS SELECT count(*) AS c FROM p.t
CREATE TABLE p.n AS SELECT * FROM z
CREATE TABLE p.n AS SELECT * FROM p.t
CREATE TEMP TABLE n AS SELECT * FROM p.t
CREATE TABLE IF NOT EXISTS z AS SELECT * FROM p.t
CREATE TEMP TABLE n(a)
CREATE INDEX p.n ON t(b)
CREATE UNIQUE INDEX p.n ON t(a)
CREATE INDEX p.n ON t(b) WHERE a > 1
CREATE INDEX p.n ON t(a + 1)
CREATE INDEX IF NOT EXISTS p.i ON t(a)
CREATE VIEW p.n AS SELECT * FROM t
CREATE VIEW n AS SELECT * FROM z
CREATE TRIGGER p.n AFTER INSERT ON t BEGIN DELETE FROM v; END
CREATE TEMP TRIGGER n AFTER INSERT ON p.t BEGIN INSERT INTO z VALUES (1, 2); END
CREATE TEMP TRIGGER n AFTER INSERT ON main.z BEGIN INSERT INTO p.v SELECT * FROM p.t; END
ALTER TABLE p.t RENAME TO n
ALTER TABLE p.t RENAME COLUMN b TO n
ALTER TABLE p.t ADD COLUMN n DEFAULT 5
ALTER TABLE p.t DROP COLUMN b
ALTER TABLE z RENAME TO n
ALTER TABLE z RENAME COLUMN b TO n
DROP TABLE p.t
DROP TABLE p.par
DROP TABLE IF EXISTS p.missing
DROP TABLE t
DROP INDEX p.i
DROP VIEW p.vw
DROP TRIGGER p.tr
DROP TABLE z
ANALYZE
ANALYZE p
ANALYZE p.t
ANALYZE p.i
ANALYZE main
REINDEX
REINDEX p.t
REINDEX p.i
REINDEX NOCASE
VACUUM
VACUUM p
VACUUM INTO 'DIR/copy.db'
VACUUM p INTO 'DIR/copy.db'
EXPLAIN QUERY PLAN SELECT * FROM p.t
EXPLAIN QUERY PLAN INSERT INTO z SELECT * FROM p.t
EXPLAIN SELECT * FROM p.t
BEGIN
BEGIN IMMEDIATE
BEGIN EXCLUSIVE
COMMIT
SAVEPOINT s1
DETACH p
ATTACH 'DIR/other.db' AS o
ATTACH ':memory:' AS o
CREATE TEMP TABLE n AS SELECT * FROM z
CREATE TEMP TABLE n AS SELECT count(*) AS c FROM z
CREATE TEMP TABLE n AS SELECT * FROM mu
CREATE TABLE n AS SELECT * FROM z
CREATE TABLE n AS SELECT * FROM tu
CREATE TABLE p.n AS SELECT * FROM tu
INSERT INTO tu SELECT a + 5, b FROM z
INSERT INTO tu SELECT a + 5, b FROM p.t
INSERT INTO tu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT b FROM z WHERE a = 1)
INSERT INTO tu VALUES (1, 'n') ON CONFLICT DO UPDATE SET b = (SELECT max(b) FROM p.t)
INSERT INTO tu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = excluded.b WHERE EXISTS (SELECT 1 FROM p.t)
INSERT INTO tu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = excluded.b WHERE EXISTS (SELECT 1 FROM z)
INSERT INTO mu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT max(b) FROM p.t)
INSERT INTO mu VALUES (1, 'n') ON CONFLICT DO UPDATE SET b = (SELECT b FROM p.u WHERE a = excluded.a)
INSERT INTO mu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = excluded.b WHERE EXISTS (SELECT 1 FROM p.t)
INSERT INTO mu SELECT a, b FROM z WHERE true ON CONFLICT(a) DO UPDATE SET b = (SELECT count(*) FROM p.t)
INSERT INTO p.u VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT b FROM z WHERE a = 1)
INSERT INTO p.u VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT b FROM tu WHERE a = 1)
INSERT INTO tu VALUES (9, 'n') RETURNING (SELECT count(*) FROM z), (SELECT count(*) FROM p.t)
UPDATE tu SET b = (SELECT b FROM z WHERE z.a = tu.a)
UPDATE tu SET b = (SELECT b FROM p.t WHERE p.t.a = tu.a)
UPDATE tu SET b = z.b FROM z WHERE z.a = tu.a
UPDATE tu SET b = 1 RETURNING (SELECT max(b) FROM z)
DELETE FROM tu WHERE a IN (SELECT a FROM z)
DELETE FROM tu WHERE a IN (SELECT a FROM p.t)
DELETE FROM tu RETURNING (SELECT max(b) FROM p.t)
SELECT * FROM tu, z
SELECT * FROM tu
SELECT tu.a FROM tu JOIN p.t t ON t.a = tu.a
ALTER TABLE tu RENAME TO n
DROP TABLE tu
CREATE INDEX temp.n ON tu(b)
ATTACH (SELECT 'DIR/' || 'other.db') AS o
ATTACH (SELECT 'DIR/' || min(b) FROM p.t) AS o
ATTACH (SELECT 'DIR/' || min(b) FROM z) AS o
VACUUM p INTO (SELECT 'DIR/' || 'copy2.db')
VACUUM INTO (SELECT 'DIR/' || min(b) FROM p.t)""".split("\n")
for name in "application_id auto_vacuum cache_size cache_spill collation_list compile_options data_version database_list encoding foreign_key_check foreign_key_list(c) foreign_keys freelist_count function_list incremental_vacuum index_info(i) index_list(t) index_xinfo(i) integrity_check integrity_check(t) journal_mode journal_size_limit locking_mode max_page_count mmap_size optimize page_count page_size quick_check schema_version secure_delete synchronous table_info(t) table_list table_list(t) table_xinfo(t) temp_store user_version wal_autocheckpoint wal_checkpoint defer_foreign_keys query_only recursive_triggers busy_timeout foreign_key_check(c)".split():
    S += [f"PRAGMA {name}", f"PRAGMA p.{name}"]
S += ["PRAGMA p.user_version = 5", "PRAGMA user_version = 5", "PRAGMA p.application_id = 5", "PRAGMA p.journal_mode = delete", "PRAGMA p.journal_mode = wal", "PRAGMA p.synchronous = off", "PRAGMA p.cache_size = 5"]
for f, a in {"table_info": ["'t'", "'t', 'p'"], "table_xinfo": ["'t'", "'t', 'p'"], "index_list": ["'t'", "'t', 'p'"], "index_info": ["'i'", "'i', 'p'"], "index_xinfo": ["'i'"], "foreign_key_list": ["'c'", "'c', 'p'"], "foreign_key_check": ["", "'c'", "'c', 'p'"], "table_list": ["", "'t'"], "integrity_check": ["", "'t'"], "quick_check": [""], "optimize": ["", "'0'", "'1'", "'2'", "-1", "0x10002"], "database_list": [""], "user_version": [""], "schema_version": [""], "page_count": [""], "freelist_count": [""], "journal_mode": [""], "encoding": [""], "function_list": [""], "collation_list": [""]}.items():
    S += [f"SELECT * FROM pragma_{f}({x})" for x in a]
    S += [f"SELECT x.* FROM (SELECT {a[-1].split(',')[0] or 1} AS n) y, pragma_{f}(y.n) x"] if a[-1] else []
S += ["SELECT m.name, x.name FROM p.sqlite_master m, pragma_table_info(m.name) x WHERE m.type = 'table'", "SELECT m.name, x.* FROM p.sqlite_master m, pragma_index_list(m.name) x"]
print_ = []
for jm in ("wal", "delete"):
    for mw in ("main delete", "main wal"):
        for stat in ("", " stat"):
            base = [f"o> PRAGMA journal_mode = {jm}"] + ["o> " + x for x in P] + (["o> ANALYZE"] if stat else []) + ["o!"] + (["PRAGMA journal_mode = wal"] if mw == "main wal" else []) + M + ["PRAGMA foreign_keys = ON", "ATTACH 'DIR/p.db' AS p"]
            after = ["SELECT count(*) FROM p.sqlite_master", "SELECT * FROM z", "SELECT * FROM tu", "SELECT * FROM mu", "SELECT * FROM n"]
            for q in S:
                for how, L in {"first": [q], "again": [q, q], "after a read": ["SELECT * FROM p.v", q], "source read, then changed": ["SELECT * FROM p.t", "SELECT * FROM p.u", "SELECT * FROM z", "o> UPDATE t SET b = 'theirs'", "o> UPDATE u SET b = b || 'theirs'", "o>m UPDATE z SET b = 'theirs'", "o!", "o!m", q], "prepared": ["p 1 " + q, "n 1", "n 1"], "tx": ["BEGIN", q, q, "COMMIT"], "tx, then DETACH": ["BEGIN", q, "DETACH p", "COMMIT"], "tx, then another writes": ["BEGIN", q, "o> INSERT INTO v VALUES (50, 'o')", "o!", "o>m INSERT INTO z VALUES (50, 'o')", "o!m", q, "COMMIT"], "tx back": ["BEGIN", q, "ROLLBACK", q]}.items():
                    print(f"=== plain:{q} | {how} [{jm}, {mw}{stat}]"); print("\n".join(base + L + after))
