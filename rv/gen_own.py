"""gen_own.py : a statement is prepared, then the SAME connection changes the schema, then the statement runs. No other connection."""
P = ["CREATE TABLE t(a, b)", "CREATE INDEX i ON t(a)", "CREATE TABLE u(a INTEGER PRIMARY KEY, b)", "INSERT INTO t VALUES (1, 'one'), (2, 'two'), (3, 'three')", "INSERT INTO u VALUES (1, 'u1'), (2, 'u2')"]
D = {"drop": ["DROP TABLE {0}t"], "drop, page used": ["DROP TABLE {0}t", "CREATE TABLE {0}x(q, r, s)", "INSERT INTO {0}x VALUES (7, 8, 9), (10, 11, 12)"], "made again": ["DROP TABLE {0}t", "CREATE TABLE {0}x(q)", "CREATE TABLE {0}t(b, a)", "INSERT INTO {0}t VALUES ('new', 5)"], "index": ["CREATE INDEX {0}k ON t(b, a)"], "unique": ["CREATE UNIQUE INDEX {0}k ON t(a)"],
     "drop index": ["DROP INDEX {0}i"], "drop index, page used": ["DROP INDEX {0}i", "CREATE TABLE {0}x(q)", "INSERT INTO {0}x VALUES (99)"], "column": ["ALTER TABLE {0}t ADD COLUMN c DEFAULT 5"], "drop column": ["DROP INDEX {0}i", "ALTER TABLE {0}t DROP COLUMN a"], "rename": ["ALTER TABLE {0}t RENAME TO n"], "trigger": ["CREATE TRIGGER {0}tr AFTER INSERT ON t BEGIN INSERT INTO u VALUES (new.a + 50, 'tr'); END"], "temp trigger": ["CREATE TEMP TRIGGER tt AFTER INSERT ON {0}t BEGIN INSERT INTO v_far SELECT a, b FROM q.src; END"], "temp trigger on update": ["CREATE TEMP TRIGGER tt AFTER UPDATE ON {0}t BEGIN UPDATE v_far SET b = (SELECT max(b) FROM q.src); END"], "temp trigger gone": ["DROP TRIGGER IF EXISTS early"], "other table": ["CREATE TABLE {0}y(a)"], "analyze": ["ANALYZE"]}
S = ["SELECT * FROM {0}t", "SELECT count(*) FROM {0}t", "SELECT a FROM {0}t WHERE a = 2", "SELECT a FROM {0}t WHERE a > 0", "INSERT INTO {0}t VALUES (4, 'four')", "INSERT INTO {0}t(a) VALUES (4)", "UPDATE {0}t SET a = a + 10", "DELETE FROM {0}t WHERE a = 1", "INSERT INTO {0}u SELECT a + 20, b FROM {0}t", "INSERT INTO {0}t VALUES (6, 'six') RETURNING a", "CREATE TABLE {0}z2 AS SELECT * FROM {0}t", "SELECT x.a, y.a FROM {0}t x, {0}u y WHERE x.a = y.a"]
for d in ("main.", "p."):
    for jm in ("delete", "wal"):
        for dn, ddl in D.items():
            for s in S:
                for how in ("auto", "tx", "tx, prepared before", "tx, stepped before", "tx back", "savepoint back"):
                    L = [f"o> PRAGMA journal_mode = {jm}", "o> CREATE TABLE v(a)", "o!", f"o>q PRAGMA journal_mode = {jm}", "o>q CREATE TABLE src(a, b)", "o>q INSERT INTO src VALUES (1, 'src')", "o>q CREATE TABLE v_far(a, b)", "o!q", f"PRAGMA journal_mode = {jm}", "ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
                    L += [(q.replace("INDEX i", f"INDEX {d}i") if "INDEX" in q else q.replace("TABLE ", f"TABLE {d}").replace("INTO ", f"INTO {d}")) for q in P]
                    if dn == "temp trigger gone": L += [f"CREATE TEMP TRIGGER early AFTER INSERT ON {d}t BEGIN INSERT INTO v_far SELECT a, b FROM q.src; END"]
                    p, run, ddls = "p 1 " + s.format(d), ["n 1", "n 1"] if s[0] == "S" else ["n 1"], [x.format(d) for x in ddl]
                    if how == "auto": L += [p] + ddls + run
                    elif how == "tx": L += ["BEGIN", p] + ddls + run + ["COMMIT"]
                    elif how == "tx, prepared before": L += [p, "BEGIN"] + ddls + run + ["COMMIT"]
                    elif how == "tx, stepped before": L += [p, "n 1", "r 1", "BEGIN"] + ddls + run + ["COMMIT"]
                    elif how == "tx back": L += ["BEGIN"] + ddls + [p, "ROLLBACK"] + run
                    else: L += ["BEGIN", "SAVEPOINT s"] + ddls + [p, "ROLLBACK TO s"] + run + ["COMMIT"]
                    print(f"=== own:{d} {s} | {dn} | {how} [{jm}]"); print("\n".join(L + [f"PRAGMA {d}integrity_check", f"SELECT * FROM {d}t", f"SELECT * FROM {d}u", "SELECT * FROM q.v_far"]))
