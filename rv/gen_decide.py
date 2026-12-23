"""gen_decide.py : an aggregate in the ORDER BY of a one-row SELECT that reads an attached file."""
O = ["max((SELECT max(a) FROM {0}.t))", "sum(c + (SELECT max(a) FROM {0}.t))", "count((SELECT a FROM {0}.t LIMIT 1))", "max(c) + (SELECT max(a) FROM {0}.t)", "(SELECT max(a) FROM {0}.t)"]
H = ["SELECT max(c) FROM main.m", "SELECT a, max(c) FROM main.m", "SELECT count(*) FROM p.t", "SELECT max(c) FROM temp.s"]
for jm in ("wal", "delete"):
    b = [f"o> PRAGMA journal_mode = {jm}", "o> CREATE TABLE t(a INTEGER PRIMARY KEY, c)", "o> INSERT INTO t VALUES (1, 3), (2, 1), (3, 2)", "o!", f"o>m PRAGMA journal_mode = {jm}", "o>m CREATE TABLE m(a INTEGER PRIMARY KEY, c)", "o>m INSERT INTO m VALUES (1, 30), (2, 10)", "o!m", "CREATE TEMP TABLE s(a, c)", "INSERT INTO s VALUES (1, 2)", "ATTACH 'DIR/p.db' AS p"]
    for h in H:
        for o in O:
            for f in ("p", "main"):
                s = f"{h} ORDER BY {o.format(f).replace('main.t', 'main.m')}"
                for n, x in {"run": [s], "prepared": ["p 1 " + s, "n 1", "r 1", "n 1"], "tx": ["BEGIN", s, "o> UPDATE t SET c = 9", "o>m UPDATE m SET c = 9", "DETACH p", "COMMIT"], "locked": ["o> BEGIN EXCLUSIVE", "o>m BEGIN EXCLUSIVE", s], "row value": [f"SELECT ({s})", f"INSERT INTO s(a) SELECT * FROM ({s})", "SELECT * FROM s"], "pages read before": ["SELECT * FROM p.t", "SELECT * FROM main.m", s]}.items():
                    print(f"=== decide:{s} | {n} [{jm}]"); print("\n".join(b + x))
