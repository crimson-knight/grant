"""gen_places.py [list] : every statement kind x file x name x moment x other connection, in both journal modes."""
import sys, itertools
X = {"main": "m", "p": "", "q": "q"}           # schema -> key of another connection's file
U = {"main": "only_m", "p": "only_p", "q": "only_q", "temp": "only_s"}
ROWS = {"main": "(1, 'm1')", "p": "(1, 'p1'), (2, 'p2')", "q": "(1, 'q1'), (2, 'q2'), (3, 'q3')"}
def setup(mode):
    out = []
    for f, k in X.items():
        c = f"o>{k} "
        out += [c + s for s in (f"PRAGMA journal_mode = {mode}", "CREATE TABLE t(a INTEGER PRIMARY KEY, c)", f"INSERT INTO t VALUES {ROWS[f]}", "CREATE INDEX t_c ON t(c)",
            f"CREATE TABLE {U[f]}(a INTEGER PRIMARY KEY, c)", f"INSERT INTO {U[f]} VALUES {ROWS[f]}", f"CREATE INDEX {U[f]}_c ON {U[f]}(c)",
            "CREATE TABLE log(n PRIMARY KEY, d)", "INSERT INTO log VALUES (1, 1), (2, 2), (3, 3)", "CREATE TABLE par(id INTEGER PRIMARY KEY)", "INSERT INTO par VALUES (1), (2)",
            "CREATE TABLE kid(id INTEGER PRIMARY KEY, x REFERENCES par(id) ON DELETE CASCADE ON UPDATE CASCADE)", "INSERT INTO kid VALUES (1, 1)", "CREATE TABLE seen(n)")] + [f"o!{k}"]
    return out + ["CREATE TEMP TABLE only_s(a INTEGER PRIMARY KEY, c)", "INSERT INTO only_s VALUES (1, 's1'), (2, 's2'), (3, 's3'), (4, 's4')", "ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
# a name: (how it is written, file it means, table in that file, lines that make the collision)
VW = lambda over: f"CREATE VIEW main.vx AS SELECT a, c FROM {over}"
def vx(f): return [f"o>{X[f]} CREATE TABLE vx(a INTEGER PRIMARY KEY, c)", f"o>{X[f]} INSERT INTO vx SELECT * FROM t", f"o!{X[f]}"] if f in X else ["CREATE TEMP TABLE vx(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.vx VALUES (1, 's')"]
NAMES = {}
for f in ("main", "p", "q", "temp"): NAMES[f"{f}, only there"] = (f"{f}.{U[f]}", f, U[f], [])
for f in ("main", "p", "q"): NAMES[f"{f}, the same name in all"] = (f"{f}.t", f, "t", [])
for f in ("p", "q", "temp"): NAMES[f"bare, only in {f}"] = (U[f], f, U[f], [])
NAMES["bare, in all"] = ("t", "main", "t", [])
NAMES["bare, in all and TEMP"] = ("t", "temp", "t", ["CREATE TEMP TABLE t(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.t VALUES (1, 's1'), (2, 's2'), (3, 's3'), (4, 's4')"])
for f in ("p", "q", "temp"): NAMES[f"{f}, beside a view of main over p"] = (f"{f}.vx", f, "vx", vx(f) + [VW("only_p")])
NAMES["main's view over main, q has the name"] = ("main.vx", "main", "vx", vx("q") + [VW("only_m")])
NAMES["bare, main's view over main, q has the name"] = ("vx", "main", "vx", vx("q") + [VW("only_m")])
NAMES["bare, main's view over p"] = ("vx", "p", "only_p", [VW("only_p")])
NAMES["main's constant view"] = ("main.vx", "main", "vx", ["CREATE VIEW main.vx AS SELECT 1 AS a, 2 AS c"])
# statements that read R; writes go to W
READS = {
 "SELECT": "SELECT a FROM R", "count(*)": "SELECT count(*) FROM R", "max": "SELECT max(a) FROM R", "WHERE key": "SELECT c FROM R WHERE a = 2", "WHERE index": "SELECT a FROM R WHERE c > 'a'",
 "FROM subquery": "SELECT count(*) FROM (SELECT a FROM R)", "IN (SELECT)": "SELECT 'q2' IN (SELECT c FROM R)", "IN table": "SELECT (1, 2) IN R", "EXISTS": "SELECT EXISTS (SELECT 1 FROM R)",
 "scalar": "SELECT (SELECT max(a) FROM R)", "UNION": "SELECT 0 UNION SELECT a FROM R", "WITH": "WITH w AS (SELECT a FROM R) SELECT count(*) FROM w", "recursive WITH": "WITH RECURSIVE w(a) AS (SELECT 1 UNION ALL SELECT w.a + 1 FROM w WHERE w.a < (SELECT max(a) FROM R)) SELECT count(*) FROM w",
 "WITH of the name": "WITH NAME(a) AS (SELECT 9) SELECT a, (SELECT count(*) FROM R) FROM NAME", "join of two files": "SELECT count(*) FROM q.log, R", "LIMIT": "SELECT n FROM main.log LIMIT (SELECT min(a) FROM R)", "ORDER BY aggregate": "SELECT count(*) FROM main.log ORDER BY max((SELECT max(a) FROM R))",
 "x IN ()": "SELECT (SELECT a FROM R) IN ()", "false WHERE": "SELECT 1 WHERE 0 AND EXISTS (SELECT 1 FROM R)", "folded aggregate": "SELECT (SELECT count(log.n) FROM (SELECT count(log.d) AS k, c FROM R) GROUP BY c LIMIT 1) FROM main.log",
}
RW = {
 "DELETE, IN": "DELETE FROM W WHERE n IN (SELECT a FROM R)", "DELETE, IN table": "DELETE FROM W WHERE (n, 2) IN R", "DELETE, EXISTS": "DELETE FROM W WHERE EXISTS (SELECT 1 FROM R WHERE a = n AND a > 1)", "DELETE, key": "DELETE FROM W WHERE n = (SELECT max(a) FROM R)",
 "DELETE, IN ()": "DELETE FROM W WHERE (SELECT a FROM R) IN ()", "UPDATE SET": "UPDATE W SET d = (SELECT max(a) FROM R)", "UPDATE FROM": "UPDATE W SET d = r.a + 10 FROM R AS r WHERE r.a = n", "UPDATE, folded": "UPDATE W SET d = (SELECT count(log.n) FROM (SELECT count(log.d) AS k, c FROM R) GROUP BY c LIMIT 1)",
 "INSERT SELECT": "INSERT INTO W SELECT a + 10, c FROM R", "INSERT VALUES": "INSERT INTO W VALUES (20, (SELECT max(a) FROM R))", "RETURNING": "INSERT INTO W VALUES (20, 1) RETURNING (SELECT max(a) FROM R)", "upsert": "INSERT INTO W VALUES (1, 5) ON CONFLICT(n) DO UPDATE SET d = (SELECT max(a) FROM R)",
 "REPLACE": "REPLACE INTO W SELECT a, c FROM R", "CREATE TABLE AS": "CREATE TABLE WFILE.made AS SELECT a FROM R", "CREATE VIEW": "CREATE VIEW main.made AS SELECT a FROM R",
 "fails at row 3, ABORT": "INSERT INTO W SELECT 5 - a, c FROM R UNION ALL SELECT 1, 1", "fails, FAIL": "INSERT OR FAIL INTO W SELECT a + 30, c FROM R UNION ALL SELECT 1, 1", "fails, ROLLBACK": "INSERT OR ROLLBACK INTO W SELECT a + 30, c FROM R UNION ALL SELECT 1, 1",
}
# triggers in file F that read a bare name; how they fire
FIRE = {
 "direct": ("AFTER INSERT ON log", ["INSERT INTO F.log VALUES (50, 1)"]), "upsert": ("AFTER UPDATE ON log", ["INSERT INTO F.log VALUES (1, 9) ON CONFLICT(n) DO UPDATE SET d = 9"]),
 "REPLACE": ("AFTER DELETE ON log", ["PRAGMA recursive_triggers = ON", "REPLACE INTO F.log VALUES (1, 9)"]), "cascade": ("AFTER DELETE ON kid", ["PRAGMA foreign_keys = ON", "DELETE FROM F.par WHERE id = 1"]),
 "update cascade": ("AFTER UPDATE ON kid", ["PRAGMA foreign_keys = ON", "UPDATE F.par SET id = 7 WHERE id = 1"]), "DROP parent": ("AFTER DELETE ON kid", ["PRAGMA foreign_keys = ON", "DROP TABLE F.par"]),
}
# statements on one file: F the schema, N its own table, X its index
ONE = {
 "CREATE TABLE": "CREATE TABLE F.made(a)", "CREATE TABLE, exists": "CREATE TABLE F.t(a)", "CREATE TABLE IF NOT EXISTS, exists": "CREATE TABLE IF NOT EXISTS F.t(a)", "CREATE INDEX": "CREATE INDEX F.made ON N(a, c)", "CREATE INDEX, exists": "CREATE INDEX F.t_c ON N(a)",
 "CREATE INDEX, no table": "CREATE INDEX F.made ON nobody(a)", "DROP INDEX": "DROP INDEX F.N_c", "DROP INDEX, bare": "DROP INDEX N_c", "DROP INDEX, none": "DROP INDEX F.nobody", "DROP TABLE": "DROP TABLE F.N", "DROP TABLE, bare": "DROP TABLE N", "DROP TABLE, none": "DROP TABLE F.nobody", "DROP TABLE IF EXISTS, none": "DROP TABLE IF EXISTS F.nobody",
 "DROP TABLE, parent": "DROP TABLE F.par", "RENAME": "ALTER TABLE F.N RENAME TO made", "RENAME, bare": "ALTER TABLE N RENAME TO made", "RENAME, none": "ALTER TABLE nobody RENAME TO made", "RENAME COLUMN, bare": "ALTER TABLE N RENAME COLUMN c TO cc", "ADD COLUMN, bare": "ALTER TABLE N ADD COLUMN z", "ADD COLUMN": "ALTER TABLE F.N ADD COLUMN z", "DROP COLUMN": "ALTER TABLE F.log DROP COLUMN d",
 "CREATE TRIGGER": "CREATE TRIGGER F.made AFTER INSERT ON N BEGIN SELECT 1; END", "CREATE TEMP TRIGGER": "CREATE TEMP TRIGGER made AFTER INSERT ON F.N BEGIN SELECT 1; END", "CREATE TEMP TRIGGER, bare": "CREATE TEMP TRIGGER made AFTER INSERT ON N BEGIN SELECT 1; END", "CREATE TRIGGER, none": "CREATE TRIGGER F.made AFTER INSERT ON nobody BEGIN SELECT 1; END", "DROP TRIGGER, none": "DROP TRIGGER F.nobody",
 "ANALYZE file": "ANALYZE F", "ANALYZE table": "ANALYZE F.N", "ANALYZE bare": "ANALYZE N", "ANALYZE": "ANALYZE", "REINDEX table": "REINDEX F.N", "REINDEX bare": "REINDEX N", "REINDEX index": "REINDEX F.N_c", "REINDEX collation": "REINDEX BINARY", "REINDEX": "REINDEX", "VACUUM": "VACUUM F", "VACUUM INTO": "VACUUM F INTO 'DIR/copy.db'",
 "INSERT": "INSERT INTO F.N VALUES (40, 'new')", "INSERT, bare": "INSERT INTO N VALUES (40, 'new')", "UPDATE": "UPDATE F.N SET c = 'new' WHERE a = 1", "UPDATE, no row": "UPDATE F.N SET c = 1 WHERE a = 99", "DELETE": "DELETE FROM F.N", "DELETE, bare": "DELETE FROM N WHERE a = 1", "INSERT, unique fails": "INSERT INTO F.N VALUES (1, 'new')", "INSERT, no table": "INSERT INTO F.nobody VALUES (1)",
 "foreign key fails": "INSERT INTO F.kid VALUES (9, 99)", "fk on, orphan": "FK INSERT INTO F.kid VALUES (9, 99)", "fk on, cascade": "FK DELETE FROM F.par WHERE id = 1", "fk on, REPLACE": "FK REPLACE INTO F.par VALUES (1)",
 "table_info": "PRAGMA F.table_info(N)", "table_info, bare": "PRAGMA table_info(N)", "table_xinfo": "PRAGMA F.table_xinfo(N)", "table_list": "PRAGMA table_list", "table_list of a file": "PRAGMA F.table_list", "index_list": "PRAGMA F.index_list(N)", "index_list, bare": "PRAGMA index_list(N)", "index_info": "PRAGMA F.index_info(N_c)", "index_info, bare": "PRAGMA index_info(N_c)", "foreign_key_list": "PRAGMA F.foreign_key_list(kid)", "foreign_key_list, no key": "PRAGMA F.foreign_key_list(N)",
 "foreign_key_check": "PRAGMA foreign_key_check", "foreign_key_check of a file": "PRAGMA F.foreign_key_check", "foreign_key_check of a table": "PRAGMA F.foreign_key_check(kid)", "integrity_check": "PRAGMA integrity_check", "integrity_check of a file": "PRAGMA F.integrity_check", "integrity_check of a table": "PRAGMA F.integrity_check(N)", "quick_check": "PRAGMA F.quick_check", "optimize": "PRAGMA optimize", "optimize of a file": "PRAGMA F.optimize(0x10002)", "optimize(0)": "SELECT * FROM pragma_optimize(0)",
 "user_version": "PRAGMA F.user_version", "user_version = 5": "PRAGMA F.user_version = 5", "application_id = 5": "PRAGMA F.application_id = 5", "schema_version": "PRAGMA F.schema_version", "page_count": "PRAGMA F.page_count", "max_page_count": "PRAGMA F.max_page_count", "freelist_count": "PRAGMA F.freelist_count", "journal_mode": "PRAGMA F.journal_mode", "journal_mode = delete": "PRAGMA F.journal_mode = delete", "journal_mode = wal": "PRAGMA F.journal_mode = wal", "wal_checkpoint": "PRAGMA F.wal_checkpoint", "wal_checkpoint of all": "PRAGMA wal_checkpoint(TRUNCATE)", "auto_vacuum": "PRAGMA F.auto_vacuum", "incremental_vacuum": "PRAGMA F.incremental_vacuum", "encoding": "PRAGMA encoding", "synchronous": "PRAGMA F.synchronous", "cache_size": "PRAGMA F.cache_size", "data_version": "PRAGMA F.data_version", "database_list": "PRAGMA database_list",
 "pragma_table_info": "SELECT name FROM pragma_table_info('N', 'F')", "pragma_table_info, bare": "SELECT name FROM pragma_table_info('N')", "pragma_index_list": "SELECT name FROM pragma_index_list('N', 'F')", "pragma_index_info": "SELECT name FROM pragma_index_info('N_c', 'F')", "pragma_foreign_key_check": "SELECT * FROM pragma_foreign_key_check('kid', 'F')", "pragma_foreign_key_check, column": "SELECT f.* FROM (SELECT 'kid' AS k) s, pragma_foreign_key_check(s.k) f", "pragma_integrity_check": "SELECT * FROM pragma_integrity_check(10, 'F')", "pragma_table_list": "SELECT count(*) FROM pragma_table_list",
 "sqlite_schema": "SELECT count(*) FROM F.sqlite_schema", "SELECT 1": "SELECT 1", "BEGIN IMMEDIATE": "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE": "BEGIN EXCLUSIVE", "SAVEPOINT": "SAVEPOINT s", "ATTACH again": "ATTACH 'DIR/F.db' AS again", "DETACH": "DETACH F",
}
def probes(mode, tx):
    out = []
    for f, k in X.items():
        out += [f"o>{k} BEGIN IMMEDIATE", f"o>{k} ROLLBACK"]
        if mode == "delete": out += [f"o>{k} BEGIN EXCLUSIVE", f"o>{k} ROLLBACK"]
    if tx: out += ["DETACH p", "DETACH q", "ROLLBACK"]
    return out
def ends(): return [f"o>{k} {s}" for k in X.values() for s in ("SELECT * FROM log", "SELECT count(*) FROM t", "SELECT type, name, sql FROM sqlite_schema ORDER BY name", "SELECT * FROM seen")]
def emit(name, mode, pre, s, f, table, tx, other):
    """f: the file the statement means, table: its table there"""
    pragma = [x for x in s[:-1]]; s = s[-1]
    if s.startswith("FK "): pragma, s = pragma + ["PRAGMA foreign_keys = ON"], s[3:]
    out = [f"=== {name} | {tx} | {other} [{mode}]"] + setup(mode) + pre + pragma
    begin = {"alone": [], "tx": ["BEGIN"], "tx after a read": ["BEGIN", f"SELECT count(*) FROM {f}.sqlite_schema"], "tx after a write to main": ["BEGIN", "INSERT INTO main.seen VALUES (0)"], "beside an open SELECT": [f"p 3 SELECT n FROM {f}.log", "t 3"]}[tx]
    after = []; k = X.get(f)
    lock = lambda files, how: ([f"h>{X[x]} BEGIN {how}" for x in files], [f"h>{X[x]} ROLLBACK" for x in files])
    if other == "none": out += begin + [s]
    elif other == "drops the table": out += begin + [f"o>{k} DROP TABLE {table}", s]
    elif other == "adds a column": out += begin + [f"o>{k} ALTER TABLE {table} ADD COLUMN zz", s]
    elif other == "drops it after the prepare": out += begin + [f"p 1 {s}", f"o>{k} DROP TABLE {table}", "n 1", "f 1"]
    elif other == "adds a column after the prepare": out += begin + [f"p 1 {s}", f"o>{k} ALTER TABLE {table} ADD COLUMN zz", "n 1", "f 1"]
    elif other in ("holds EXCLUSIVE on it", "holds the write lock on it"):
        a, b = lock([f], "EXCLUSIVE" if "EXCL" in other else "IMMEDIATE"); out += begin + a + [s] + b + [s]
    elif other == "holds EXCLUSIVE on the rest":
        a, b = lock([x for x in X if x != f], "EXCLUSIVE"); out += begin + a + [s] + b
    out += probes(mode, tx.startswith("tx"))
    if tx.startswith("beside"): out += ["n 3", "f 3"] + probes(mode, False)
    print("\n".join(out + ends()))
TX = ("alone", "tx", "tx after a read", "beside an open SELECT")
OTHER = ("none", "drops the table", "adds a column", "drops it after the prepare", "adds a column after the prepare", "holds EXCLUSIVE on it", "holds the write lock on it", "holds EXCLUSIVE on the rest")
def all_cases():
    for mode in ("wal", "delete"):
        for tx in TX:
            for other in OTHER:
                for n, (written, f, table, pre) in NAMES.items():
                    if f == "temp" and other not in ("none", "holds EXCLUSIVE on the rest"): continue
                    if "view" in n and table == "vx" and f == "main" and "column" in other: continue
                    drop = lambda x: x.replace("DROP TABLE vx", "DROP VIEW vx") if f == "main" else x
                    for kind, sql in READS.items(): yield ("read", f"{kind}, {n}"), mode, pre, [sql.replace("NAME", table).replace("R", written) if kind == "WITH of the name" else sub(sql, written)], f, table, tx, other
                    if tx == "beside an open SELECT" and other != "none": continue
                    for w in ("main", "q"):
                        for kind, sql in RW.items():
                            if kind == "CREATE VIEW" and w == "q": continue
                            yield ("write", f"{kind} to {w}, {n}"), mode, pre, [sub(sql, written).replace("WFILE", w).replace("INTO W ", f"INTO {w}.log ").replace("FROM W ", f"FROM {w}.log ").replace("UPDATE W ", f"UPDATE {w}.log ")], f, table, tx, other
                for f in X:
                    for kind, sql in ONE.items():
                        if "F" not in sql.replace("FROM", "").replace("FK", "").replace("INFO", "") and "N" not in sql and f != "p" and kind not in (): 
                            if f != "main" or kind in ("SELECT 1",): continue
                        s = sql.replace("DIR/F.db", "DIR/main.db" if f == "main" else f"DIR/{f}.db")
                        s = s.replace("F.", f + ".").replace("'F'", f"'{f}'").replace("ANALYZE F", f"ANALYZE {f}").replace("VACUUM F", f"VACUUM {f}").replace("DETACH F", f"DETACH {f}")
                        import re
                        s = re.sub(r"\bN(_c)?\b", lambda m: U[f] + (m.group(1) or ""), s)
                        yield ("one", f"{kind}, {f}"), mode, [], [s], f, U[f], tx, other
                    if other in ("none", "holds EXCLUSIVE on the rest", "holds EXCLUSIVE on it") and tx != "beside an open SELECT":
                        for how, (event, lines) in FIRE.items():
                            for reads, body in {"t": "SELECT count(*) FROM t", "its own table": f"SELECT count(*) FROM {U[f]}", "a table of another file": f"SELECT count(*) FROM {U['p' if f != 'p' else 'main']}", "the view's name": "SELECT count(*) FROM vx"}.items():
                                for temp in (False, True):
                                    head = f"CREATE TEMP TRIGGER tr {event.replace(' ON ', f' ON {f}.')}" if temp else f"CREATE TRIGGER {f}.tr {event}"
                                    pre = (vx("q") + [VW("only_m")]) if reads == "the view's name" else []
                                    yield ("trigger", f"{'TEMP trigger on' if temp else 'trigger in'} {f} reads {reads}, fired by {how}"), mode, pre + [f"{head} BEGIN INSERT INTO seen {body}; END"], [x.replace("F.", f + ".") for x in lines], f, "log", tx, other
                                    if tx == "tx" and other == "none": yield ("trigger", f"{'TEMP trigger on' if temp else 'trigger in'} {f} reads {reads}, fired by {how}"), mode, pre + [f"{head} BEGIN INSERT INTO seen {body}; END"], [x.replace("F.", f + ".") for x in lines], f, "log", "tx after a write to main", other
def sub(sql, written):
    import re
    return re.sub(r"\bR\b", written, sql)
if __name__ == "__main__":
    part, of = (int(sys.argv[1]), int(sys.argv[2])) if len(sys.argv) > 2 else (0, 1)
    for i, ((group, name), mode, pre, s, f, table, tx, other) in enumerate(all_cases()):
        if i % of == part: emit(f"{group}: {name}", mode, pre, s, f, table, tx, other)
