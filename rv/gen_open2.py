"""gen_open2.py : a checkpoint of this connection between another one's change and what this connection does next. main and p in WAL mode."""
import itertools
S = {"rows": "SELECT rowid, a, b FROM {d}t", "desc": "SELECT rowid, a FROM {d}t ORDER BY rowid DESC", "index": "SELECT a FROM {d}t WHERE a > 0", "pk": "SELECT a, b FROM {d}u", "norowid": "SELECT a FROM {d}w", "none": None}
O = {"delete": ["DELETE FROM t WHERE a > 350", "DELETE FROM u WHERE a > 350", "DELETE FROM w WHERE a > 350"], "update": ["UPDATE t SET b = 'theirs'", "UPDATE u SET b = 'theirs'"], "ddl": ["DROP TABLE v", "CREATE INDEX tb ON t(b)", "UPDATE t SET a = a + 1000"], "drop": ["DROP TABLE t", "CREATE TABLE t(b, a)", "INSERT INTO t VALUES ('new', 1)"], "nothing": []}
K = {"passive": "PRAGMA {n}wal_checkpoint", "full": "PRAGMA {n}wal_checkpoint(FULL)", "restart": "PRAGMA {n}wal_checkpoint(RESTART)", "truncate": "PRAGMA {n}wal_checkpoint(TRUNCATE)", "no checkpoint": None}
for where, tx, (sn, s), (on, o), (kn, k), order in itertools.product(["main", "p"], ["", "tx", "tx-read", "tx-wrote"], S.items(), O.items(), K.items(), ["other first", "checkpoint first"]):
    if s is None and tx != "tx-read" and tx != "tx-wrote": continue
    if k is None and order == "checkpoint first": continue
    d, f = where + ".", "m" if where == "main" else ""
    print(f"=== open2:{where} {tx or 'auto'} {sn} {on} {kn} {order}")
    if where == "p": print("CREATE TABLE z(a, b)\nATTACH 'DIR/p.db' AS p")
    pre = f"o>{f} "
    print(f"{pre}PRAGMA journal_mode = wal")
    for t, c in (("t", "a, b"), ("u", "a INTEGER PRIMARY KEY, b"), ("v", "a, b"), ("w", "a PRIMARY KEY, b")):
        print(f"{pre}CREATE TABLE {t}({c}){' WITHOUT ROWID' if t == 'w' else ''}")
        print(f"{pre}INSERT INTO {t} WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 400) SELECT i, hex(zeroblob(40 + i % 50)) FROM n")
    print(f"{pre}CREATE INDEX ti ON t(a)")
    if tx: print("BEGIN")
    if tx == "tx-read": print(f"SELECT count(*), sum(a) FROM {d}t")
    if tx == "tx-wrote": print(f"INSERT INTO {d}v VALUES (0, 'mine')")
    if s: print("p 1 " + s.format(d=d) + "\nt 1\nt 1\nt 1")
    other = [f"x>{f} {q}" for q in o]
    ck = [k.format(n="" if where == "main" else "p.")] if k else []
    for q in (ck + other + ck if order == "checkpoint first" else other + ck): print(q)
    if s: print("n 1")
    print(f"SELECT count(*), sum(a), max(b) FROM {d}t"); print(f"UPDATE {d}u SET b = b || 'mine' WHERE a < 5"); print(f"UPDATE {d}t SET a = a + 1 WHERE a < 5")
    if tx: print("COMMIT")
    print(f"PRAGMA {d}integrity_check")
