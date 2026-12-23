"""gen_panel.py : the panel's four kinds and its open points, with main and p, both journal modes, pages cached or not.
After each statement in a transaction: which files does it keep? Shown by a later read, a later write over another's change, and DETACH."""
ROWS = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 600)"
def make(pre, d=""):
    return [f"{pre}CREATE TABLE {d}src(id INTEGER PRIMARY KEY, q)", f"{pre}INSERT INTO {d}src {ROWS} SELECT i, i * 10 FROM n", f"{pre}CREATE TABLE {d}t(id INTEGER PRIMARY KEY, a)", f"{pre}INSERT INTO {d}t VALUES (1, 'a1'), (2, 'a2')", f"{pre}CREATE TABLE {d}far(id INTEGER PRIMARY KEY, q)", f"{pre}INSERT INTO {d}far VALUES (1, 100)", f"{pre}CREATE TABLE {d}cfg(path)", f"{pre}INSERT INTO {d}cfg VALUES ('')"]
kinds = {
 "ctas main from p": ([], "CREATE TABLE main.k1 AS SELECT * FROM p.src"), "ctas p from main": ([], "CREATE TABLE p.k1 AS SELECT * FROM main.src"), "ctas p from q": ([], "CREATE TABLE p.k1 AS SELECT * FROM q.src"), "ctas p from p": ([], "CREATE TABLE p.k1 AS SELECT * FROM p.src"),
 "ctas temp from main": ([], "CREATE TEMP TABLE k1 AS SELECT * FROM main.src"), "ctas temp from p": ([], "CREATE TEMP TABLE k1 AS SELECT * FROM p.src"),
 "upsert main reads p": ([], "INSERT INTO main.t VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM p.src)"), "upsert p reads main": ([], "INSERT INTO p.t VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM main.src)"), "upsert p reads q": ([], "INSERT INTO p.t VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM q.src)"),
 "upsert where": ([], "INSERT INTO main.t VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = 5 WHERE (SELECT count(*) FROM p.src) > 1"), "upsert no conflict": ([], "INSERT INTO main.t VALUES (77, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM p.src)"),
 "upsert in trigger": (["CREATE TEMP TRIGGER up AFTER UPDATE ON main.t BEGIN INSERT INTO only_p VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM q.src); END"], "UPDATE main.t SET a = 'z' WHERE id = 1"),
 "upsert temp reads main": (["CREATE TEMP TABLE tt(id INTEGER PRIMARY KEY, a)", "INSERT INTO tt VALUES (1, 0)"], "INSERT INTO tt VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM main.src)"), "upsert temp where main": (["CREATE TEMP TABLE tt(id INTEGER PRIMARY KEY, a)", "INSERT INTO tt VALUES (1, 0)"], "INSERT INTO tt VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = 5 WHERE (SELECT count(*) FROM main.src) > 1"), "upsert temp reads p": (["CREATE TEMP TABLE tt(id INTEGER PRIMARY KEY, a)", "INSERT INTO tt VALUES (1, 0)"], "INSERT INTO tt VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = (SELECT max(q) FROM p.src)"), "upsert temp where p": (["CREATE TEMP TABLE tt(id INTEGER PRIMARY KEY, a)", "INSERT INTO tt VALUES (1, 0)"], "INSERT INTO tt VALUES (1, 2) ON CONFLICT(id) DO UPDATE SET a = 5 WHERE (SELECT count(*) FROM p.src) > 1"), "insert select": ([], "INSERT INTO main.t SELECT id + 5000, q FROM p.src"), "insert select p": ([], "INSERT INTO p.t SELECT id + 5000, q FROM main.src"), "update from": ([], "UPDATE main.t SET a = s.q FROM p.src s WHERE s.id = main.t.id"), "returning": ([], "INSERT INTO main.t VALUES (88, 1) RETURNING (SELECT max(q) FROM p.src)"),
 "trigger reads": (["CREATE TEMP TRIGGER tr AFTER UPDATE ON main.t BEGIN INSERT INTO only_main SELECT id + 5000, max(q) FROM p.src; END"], "UPDATE main.t SET a = 'z' WHERE id = 1"), "select": ([], "SELECT max(q) FROM p.src"), "fk check": ([], "SELECT count(*) FROM pragma_foreign_key_check((SELECT 't'))"), "table info": ([], "SELECT x.name FROM p.sqlite_master m, pragma_table_info(m.name) x"), "optimize": ([], "SELECT * FROM pragma_optimize('1')"),
 "attach subquery": ([], "ATTACH (SELECT max(path) FROM p.cfg) AS r"), "attach subquery main": ([], "ATTACH (SELECT max(path) FROM main.cfg) AS r"), "vacuum into": ([], "VACUUM p INTO (SELECT max(path) FROM p.cfg)"), "reindex": ([], "REINDEX p.src"), "analyze": ([], "ANALYZE p.src")}
def base(jm, mjm):
    L = []
    for f in ("", "q"): L += [f"o>{f} PRAGMA journal_mode = {jm}"] + make(f"o>{f} ") + [f"o>{f} CREATE TABLE only_{f or 'p'}(id INTEGER PRIMARY KEY, a)", f"o>{f} INSERT INTO only_{f or 'p'} VALUES (1, 'o')", f"o>{f} CREATE TABLE log2(id INTEGER PRIMARY KEY, q)" if not f else "o>q CREATE TABLE logq(a)", f"o!{f}"]
    # main made by another connection too, so that none of its pages is cached
    L += [f"o>m PRAGMA journal_mode = {mjm}"] + make("o>m ") + ["o>m CREATE TABLE only_main(id INTEGER PRIMARY KEY, a)", "o>m CREATE TABLE z(a, b)", "o!m"]
    return L + ["ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
W = {"p": "", "q": "q", "main": "m"}
for jm in ("wal", "delete"):
    for mjm in ("wal", "delete"):
        for kn, (setup, s) in kinds.items():
            b = base(jm, mjm) + setup
            hows = {"run": [s], "prepared": ["p 1 " + s, "n 1"], "tx": ["BEGIN", s, "COMMIT"], "tx detach": ["BEGIN", s, "DETACH p", "DETACH q", "COMMIT"], "cached, changed": ["SELECT max(q) FROM main.src", "SELECT max(q) FROM p.src", "SELECT max(q) FROM q.src", "o> UPDATE src SET q = q + 7", "o>q UPDATE src SET q = q + 7", "o>m UPDATE src SET q = q + 7", s],
                    "select open": ["p 2 SELECT q FROM p.src", "t 2", s, "n 2"], "locked p": ["o> BEGIN EXCLUSIVE", s, "o> COMMIT", s], "locked main": ["o>m BEGIN EXCLUSIVE", s, "o>m COMMIT", s], "locked q": ["o>q BEGIN EXCLUSIVE", s, "o>q COMMIT", s]}
            for f, c in W.items():   # what the transaction keeps of each file
                hows[f"tx keeps {f}"] = ["BEGIN", s, f"o>{c} UPDATE far SET q = 101", f"SELECT q FROM {f}.far", f"UPDATE {f}.far SET q = q + 1", f"SELECT q FROM {f}.far", "COMMIT", f"SELECT q FROM {f}.far"]
            for hn, h in hows.items():
                print(f"=== panel:{kn} | {hn} [{jm}, main {mjm}]"); print("\n".join(b + h + ["SELECT count(*), max(q) FROM k1", "SELECT * FROM main.t WHERE id < 100", "SELECT * FROM p.t WHERE id < 100", "SELECT * FROM only_main", "SELECT * FROM only_p", "SELECT * FROM tt", "PRAGMA integrity_check"]))
        # settings changed after the prepare
        trig = {"recursive_triggers": ("CREATE TEMP TRIGGER d AFTER DELETE ON {0}.t BEGIN INSERT INTO {1} SELECT id + 5000, q FROM {2}.src WHERE id < 3; END", "REPLACE INTO {0}.t VALUES (1, 'x')"), "foreign_keys": ("CREATE TEMP TRIGGER d AFTER DELETE ON {0}.kid BEGIN INSERT INTO {1} SELECT id + 5000, q FROM {2}.src WHERE id < 3; END", "DELETE FROM {0}.t WHERE id = 1")}
        for setting, (tr, s) in trig.items():
            for a, w, r in (("main", "log2", "p"), ("main", "log2", "q"), ("p", "log2", "main"), ("p", "only_main", "q"), ("main", "only_main", "p")):
                for order in ("on after", "off after", "on in tx"):
                    kid = [f"CREATE TABLE {a}.kid(id INTEGER PRIMARY KEY, x REFERENCES t(id) ON DELETE CASCADE)", f"INSERT INTO {a}.kid VALUES (1, 1)"]
                    q = "p 1 " + s.format(a)
                    seq = [f"PRAGMA {setting} = 0", q, f"PRAGMA {setting} = 1", "n 1"] if order == "on after" else [f"PRAGMA {setting} = 1", q, f"PRAGMA {setting} = 0", "n 1"] if order == "off after" else ["PRAGMA recursive_triggers = 0", "PRAGMA foreign_keys = 0", q, "BEGIN", f"PRAGMA {setting} = 1", "n 1", "DETACH p", "COMMIT"]
                    print(f"=== panel:setting {setting} {order}, on {a}, writes {w}, reads {r} | [{jm}, main {mjm}]"); print("\n".join(base(jm, mjm) + kid + [tr.format(a, w, r)] + seq + ["SELECT * FROM only_main", "SELECT * FROM log2", "SELECT * FROM main.t", "SELECT * FROM p.t"]))
        # prepared with nothing attached, then attached; and an open SELECT that must keep its lock
        for s in ("CREATE INDEX i ON only_p(a)", "SELECT * FROM only_p", "INSERT INTO only_p VALUES (9, 9)", "DROP TABLE only_p", "ALTER TABLE only_p RENAME TO n", "ANALYZE only_p", "REINDEX only_p", "CREATE TEMP TRIGGER late AFTER INSERT ON only_p BEGIN SELECT 1; END"):
            b = base(jm, mjm); b = b[:-2]
            print(f"=== panel:before attach {s} | [{jm}, main {mjm}]"); print("\n".join(b + ["p 1 " + s, "ATTACH 'DIR/p.db' AS p", "p 2 SELECT q FROM p.src", "t 2", "n 1", "o> INSERT INTO t VALUES (50, 'o')", "t 2", "n 2", "o> INSERT INTO t VALUES (51, 'o')", "p 1 CREATE INDEX i2 ON t(a)", "n 1", "SELECT * FROM only_p", "PRAGMA p.integrity_check"]))

# errors that name a table: written plainly, with its file, with an alias, in a trigger, through a view
for f in ("main", "p", "temp"):
    b = base("wal", "wal") + [f"CREATE {'TEMP ' if f == 'temp' else ''}TABLE {'' if f == 'temp' else f + '.'}two(a, b)", f"CREATE {'TEMP ' if f == 'temp' else ''}VIEW {'' if f == 'temp' else f + '.'}vtwo AS SELECT a, b FROM two"]
    for tail in ("VALUES (1)", "SELECT 1", "(nope) VALUES (1)", "(a, b) VALUES (1)", "(a) VALUES (1, 2)", "VALUES (1, 2, 3)", "DEFAULT VALUES RETURNING nope"):
        for t in ("two", f"{f}.two", f"{f}.two AS k", "vtwo", f"{f}.vtwo"):
            print(f"=== panel:message {f} | INSERT INTO {t} {tail} [wal, main wal]"); print("\n".join(b + [f"INSERT INTO {t} {tail}", "p 1 " + f"INSERT INTO {t} {tail}"]))
        for tr in ("CREATE TRIGGER " + ("" if f == "temp" else f + "."), "CREATE TEMP TRIGGER "):
            for t in ("two", "vtwo"):
                print(f"=== panel:message {f} | {tr}g, INSERT INTO {t} {tail} [wal, main wal]"); print("\n".join(b + [f"{tr}g AFTER INSERT ON {'' if tr.startswith('CREATE TRIGGER') else f + '.'}two BEGIN INSERT INTO {t} {tail}; END", f"INSERT INTO {f}.two VALUES (1, 2)", f"p 1 INSERT INTO {f}.two VALUES (1, 2)", f"SELECT * FROM {f}.two"]))
