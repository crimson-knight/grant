"""gen_open.py : VACUUM and wal_checkpoint while a SELECT of the same connection is open; every row the SELECT still gives is printed."""
import itertools
rows = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 400)"
selects = {"rows": "SELECT rowid, a, length(b) FROM {}t", "desc": "SELECT rowid, a FROM {}t ORDER BY rowid DESC", "index": "SELECT a FROM {}t WHERE a > 0 ORDER BY a", "pk": "SELECT a, length(b) FROM {}u", "norowid": "SELECT a FROM {}w",
           "join": "SELECT x.a, y.a FROM {0}t x, {0}u y WHERE y.a = x.a", "scan": "SELECT count(*) FROM {}t", "sorted": "SELECT a FROM {}t ORDER BY b, a"}
acts = {"vacuum": ["VACUUM {n}"], "passive": ["PRAGMA {d}wal_checkpoint"], "full": ["PRAGMA {d}wal_checkpoint(FULL)"], "truncate": ["PRAGMA {d}wal_checkpoint(TRUNCATE)"], "restart": ["PRAGMA {d}wal_checkpoint(RESTART)"],
        "truncate-write": ["PRAGMA {d}wal_checkpoint(TRUNCATE)", "UPDATE {d}t SET b = 'new' WHERE a > 300", "PRAGMA {d}wal_checkpoint(TRUNCATE)"], "other": ["PRAGMA {d}wal_checkpoint(TRUNCATE)", "x>{f} DELETE FROM t WHERE a > 350", "x>{f} INSERT INTO t VALUES (999, 'theirs')", "PRAGMA {d}wal_checkpoint(TRUNCATE)"],
        "vacuum-write": ["VACUUM {n}", "INSERT INTO {d}t VALUES (1000, 'mine')", "VACUUM {n}"], "nothing": []}
for where, mode, gap, (sn, s), (an, act), steps in itertools.product(["main", "p"], ["delete", "wal"], ["gaps", "full"], selects.items(), acts.items(), [1, 120]):
    if mode == "delete" and an not in ("vacuum", "vacuum-write", "nothing"): continue
    d, f = where + ".", "m" if where == "main" else ""
    pre = f"o>{f} "
    print(f"=== open:{where} {mode} {gap} {sn} {an} after {steps}")
    if where == "p": print("CREATE TABLE z(a, b)\nATTACH 'DIR/p.db' AS p")
    print(f"PRAGMA {d}journal_mode = {mode}")
    for q in (f"CREATE TABLE {d}t(a, b)", f"CREATE INDEX {d}ti ON t(a)", f"CREATE TABLE {d}u(a INTEGER PRIMARY KEY, b)", f"CREATE TABLE {d}w(a PRIMARY KEY, b) WITHOUT ROWID",
              *[f"INSERT INTO {d}{t} {rows} SELECT i, hex(zeroblob(60 + i % 50)) FROM n" for t in "tuw"]): print(q)
    if gap == "gaps":
        for t in "tuw": print(f"DELETE FROM {d}{t} WHERE a % 3 = 0 OR a < 60")
    print("p 1 " + s.format(d)); print("t 1\n" * steps, end="")
    for q in act: print(q.format(d=d, n=where, f=f))
    print("n 1"); print(f"PRAGMA {d}integrity_check"); print(f"SELECT count(*), sum(a) FROM {d}t")
