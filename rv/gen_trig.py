"""gen_trig.py : statements that read an attached file only inside a TEMP trigger, a foreign key action's trigger or the SELECT of a CREATE TABLE."""
def body(r, w): return {
 "when": (f"WHEN EXISTS (SELECT 1 FROM {r}.u WHERE a = 1)", f"INSERT INTO v_{w} VALUES (1, 'x')"), "value": ("", f"INSERT INTO v_{w} VALUES (1, (SELECT b FROM {r}.u WHERE a = 1))"),
 "select": ("", f"INSERT INTO v_{w} SELECT a, b FROM {r}.u"), "nested": ("", f"INSERT INTO v_{w} SELECT 1, x.b FROM (SELECT b FROM {r}.u) x"), "bare": ("", f"SELECT count(*) FROM {r}.u"), "raise": ("", f"SELECT RAISE(ABORT, 'stop') FROM {r}.u WHERE a = 99"),
 "raise sub": ("", f"SELECT CASE WHEN (SELECT count(*) FROM {r}.u) > 90 THEN RAISE(ABORT, 'stop') END"), "set": ("", f"UPDATE v_{w} SET b = (SELECT max(b) FROM {r}.u)"), "where": ("", f"DELETE FROM v_{w} WHERE a IN (SELECT a FROM {r}.u)"),
 "in table": ("", f"DELETE FROM v_{w} WHERE a IN {r}.one"), "upsert": ("", f"INSERT INTO u_{w} VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT b FROM {r}.u WHERE a = 2)"), "limit": ("", f"INSERT INTO v_{w} SELECT 1, 2 LIMIT (SELECT a FROM {r}.u LIMIT 1)")}
fires = {"insert": ("AFTER INSERT ON {0}.t", "INSERT INTO {0}.t VALUES (5, 'five')"), "update": ("BEFORE UPDATE ON {0}.t", "UPDATE {0}.t SET b = 'y' WHERE a = 1"), "delete": ("AFTER DELETE ON {0}.t", "DELETE FROM {0}.t WHERE a = 1"),
 "cascade": ("AFTER DELETE ON {0}.k", "DELETE FROM {0}.u WHERE a = 2"), "drop": ("AFTER DELETE ON {0}.k", "DROP TABLE {0}.u")}
def files(jm, closed):
    L = []
    for f in ("", "q"):
        L += [f"o>{f} {s}" for s in (f"PRAGMA journal_mode = {jm}", "CREATE TABLE t(a, b)", "CREATE TABLE u(a INTEGER PRIMARY KEY, b)", "CREATE TABLE v(a, b)", "CREATE TABLE one(a)", f"CREATE TABLE v_{f or 'p'}(a, b)", f"CREATE TABLE u_{f or 'p'}(a INTEGER PRIMARY KEY, b)", f"INSERT INTO v_{f or 'p'} VALUES (1, 'v')", f"INSERT INTO u_{f or 'p'} VALUES (1, 'u')", "CREATE TABLE k(a, u REFERENCES u(a) ON DELETE CASCADE)", "INSERT INTO t VALUES (1, 'one'), (2, 'two')", "INSERT INTO u VALUES (1, 'u1'), (2, 'u2')", "INSERT INTO one VALUES (1)", "INSERT INTO v VALUES (1, 'v')", "INSERT INTO k VALUES (1, 2)")] + ([f"o!{f}"] if closed else [])
    return L + ["CREATE TABLE z(a, b)", "CREATE TABLE t(a, b)", "CREATE TABLE u(a INTEGER PRIMARY KEY, b)", "CREATE TABLE v(a, b)", "CREATE TABLE one(a)", "CREATE TABLE v_main(a, b)", "CREATE TABLE u_main(a INTEGER PRIMARY KEY, b)", "INSERT INTO v_main VALUES (1, 'v')", "INSERT INTO u_main VALUES (1, 'u')", "CREATE TABLE k(a, u REFERENCES u(a) ON DELETE CASCADE)", "INSERT INTO t VALUES (1, 'm1')", "INSERT INTO u VALUES (1, 'mu1'), (2, 'mu2')", "INSERT INTO k VALUES (1, 2)", "PRAGMA foreign_keys = ON", "ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
hows = {"run": lambda s: [s, s], "prepared": lambda s: ["p 1 " + s, "o> CREATE TABLE late(a)", "o>q ALTER TABLE u ADD COLUMN c", "n 1"], "tx": lambda s: ["BEGIN", s, "o> INSERT INTO v VALUES (7, 'o')", "o>q INSERT INTO v VALUES (7, 'o')", s, "COMMIT"], "locked": lambda s: ["o>q BEGIN EXCLUSIVE", s, "o>q COMMIT", s],
        "read before": lambda s: ["SELECT * FROM q.u", "SELECT * FROM p.u", "o>q UPDATE u SET b = 'theirs'", "o> UPDATE u SET b = 'theirs'", s]}
for jm in ("wal", "delete"):
    for t, r, w in (("main", "q", "main"), ("main", "q", "p"), ("p", "q", "main"), ("p", "main", "p"), ("p", "q", "p")):
        for bn, (when, b) in body(r, w).items():
            for fn, (on, s) in fires.items():
                for hn, h in hows.items():
                    print(f"=== trig:{fn} on {t}, {bn} reads {r}, writes {w}, {hn} [{jm}]"); print("\n".join(files(jm, True) + [f"CREATE TEMP TRIGGER tr {on.format(t)} {when} BEGIN {b}; END"] + h(s.format(t)) + ["SELECT * FROM v_main", "SELECT * FROM v_p", "SELECT * FROM v_q", "SELECT * FROM u_main", "SELECT * FROM u_p"]))
    for w in ("main.", "p.", "TEMP"):
        for q in ("SELECT * FROM q.u", "SELECT x.b, y.b FROM q.u x JOIN p.u y ON x.a = y.a", "SELECT 1 AS a WHERE EXISTS (SELECT 1 FROM q.u)", "WITH c AS (SELECT a FROM q.t) SELECT * FROM c", "SELECT a FROM q.t UNION SELECT a FROM main.u", "SELECT count(*) AS n FROM q.t"):
            s = f"CREATE TEMP TABLE n1 AS {q}" if w == "TEMP" else f"CREATE TABLE {w}n1 AS {q}"
            for hn, h in {**hows, "source changed": lambda s: ["SELECT * FROM q.u", "p 1 " + s, "o>q DROP TABLE u", "o>q CREATE TABLE u(b, a, c)", "o>q INSERT INTO u VALUES (8, 1, 'c')", "n 1"], "query only": lambda s: ["PRAGMA query_only = 1", s]}.items():
                print(f"=== trig:{s} {hn} [{jm}]"); print("\n".join(files(jm, True) + h(s) + ["SELECT * FROM n1"]))
