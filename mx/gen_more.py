"""gen_more.py : what sections 4 and 7 of PLACES.md left open: names inside views, bare targets, foreign keys with IN (), waiting, commits between two rows, false conditions in CHECK, DEFAULT and partial indexes."""
from gen_places import setup, probes, ends, X, U, vx, VW
from gen_extra import lock, TV
seen = set()
def emit(name, mode, lines, tx):
    if (name, tx, mode) in seen: raise SystemExit("twice: " + name)
    seen.add((name, tx, mode))
    print("\n".join([f"=== {name} | {tx} | none [{mode}]"] + setup(mode) + (["BEGIN"] if tx == "tx" else []) + lines + probes(mode, tx == "tx") + ends()))
out = []
def add(n, lines, txs=("alone", "tx")): out.append(("more: " + n.replace("|", "or"), lines, txs))
TT = ["CREATE TEMP TABLE t(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.t VALUES (1, 's1'), (2, 's2'), (3, 's3'), (4, 's4')"]
# names inside a view of main and inside a trigger
for body in ("SELECT a, c FROM t", "SELECT a, (SELECT count(*) FROM t) AS c FROM t", "WITH w AS (SELECT * FROM t) SELECT a, c FROM w", "SELECT x.a, y.c FROM t AS x JOIN t AS y ON x.a = y.a", "SELECT * FROM t", "SELECT 1 AS a, 'm1' IN (SELECT c FROM t) AS c", "SELECT a, c FROM inner_view"):
    V = ["CREATE VIEW main.inner_view AS SELECT a, c FROM t", f"CREATE VIEW main.vx AS {body}"]
    for s in ("SELECT * FROM vx", "SELECT * FROM main.vx", "INSERT INTO main.seen SELECT count(*) FROM vx", "DELETE FROM main.log WHERE n IN (SELECT a FROM vx)", "UPDATE main.log SET d = (SELECT count(log.n) FROM (SELECT count(log.d) AS k, c FROM vx) GROUP BY c LIMIT 1)"):
        add(f"a view of main names t, TEMP has t too: {body}: {s}", V + TT + [s])
for f in ("main", "p", "q"):
    for body in ("INSERT INTO seen SELECT count(*) FROM vx", "DELETE FROM kid WHERE id IN (SELECT a FROM vx)", "INSERT INTO seen SELECT count(*) FROM t"):
        add(f"a trigger in {f}, TEMP hides the name: {body}", (vx(f) if f != "main" else [VW("only_m")]) + TV + TT + [f"CREATE TRIGGER {f}.tr AFTER INSERT ON log BEGIN {body}; END", f"INSERT INTO {f}.log VALUES (50, 1)"])
        for over in ("a view of main",):
            if f != "main": add(f"a trigger in {f}, beside {over} of the name: {body}", vx(f) + [VW("only_m"), f"CREATE TRIGGER {f}.tr AFTER INSERT ON log BEGIN {body}; END", f"INSERT INTO {f}.log VALUES (50, 1)"])
# bare targets that a view of main and a table of p both could be
for s in ("ALTER TABLE vx ADD COLUMN z", "ALTER TABLE vx RENAME TO made", "ANALYZE vx", "REINDEX vx", "DROP TABLE vx", "DROP VIEW vx", "CREATE INDEX made ON vx(c)", "INSERT INTO vx VALUES (9, 'n')", "UPDATE vx SET c = 'n'", "DELETE FROM vx", "CREATE TEMP TRIGGER made AFTER INSERT ON vx BEGIN SELECT 1; END", "CREATE TEMP TRIGGER made INSTEAD OF INSERT ON vx BEGIN SELECT 1; END"):
    add(f"p.vx and main's view vx, bare target: {s}", vx("p") + [VW("only_m"), s])
for ev, s in (("INSERT", "INSERT INTO vx VALUES (9, 'n')"), ("UPDATE", "UPDATE vx SET c = 'n'"), ("DELETE", "DELETE FROM vx")):
    for name in ("vx", "main.vx"):
        for hide in ([], vx("p"), TV): add(f"INSTEAD OF {ev} on main's view, {name}, {['no table', 'p.vx', 'temp.vx'][[0, 1, 2][([] , vx('p'), TV).index(hide)]]}", hide + [VW("only_m"), f"CREATE TRIGGER main.tr INSTEAD OF {ev} ON vx BEGIN INSERT INTO seen VALUES (7); END", s.replace("vx", name)])
# foreign keys on, x IN ()
FK = ["PRAGMA foreign_keys = ON"]
for k, s in {"VALUES": "INSERT INTO q.log VALUES (20, (SELECT a FROM p.only_p) IN ())", "INSERT SELECT": "INSERT INTO q.log SELECT 21, 1 WHERE (SELECT a FROM p.only_p) NOT IN ()", "a child": "INSERT INTO q.kid VALUES (5, 1 + ((SELECT a FROM p.only_p) IN ()))", "an orphan": "INSERT INTO q.kid VALUES (5, 9 + ((SELECT a FROM p.only_p) IN ()))", "UPDATE": "UPDATE q.kid SET x = 2 + ((SELECT a FROM p.only_p) IN ())", "DELETE": "DELETE FROM q.par WHERE (SELECT a FROM p.only_p) NOT IN ()", "upsert": "INSERT INTO q.kid VALUES (1, 1) ON CONFLICT(id) DO UPDATE SET x = 2 + ((SELECT a FROM p.only_p) IN ())", "RETURNING": "INSERT INTO q.log VALUES (22, 1) RETURNING (SELECT a FROM p.only_p) IN ()"}.items():
    for fk in (FK, []):
        add(f"IN (), foreign keys {'on' if fk else 'off'}, {k}", fk + [s], ("alone",)); add(f"IN (), foreign keys {'on' if fk else 'off'}, {k}, p locked", fk + lock("p", s), ("alone",))
        out.append((f"more: IN (), foreign keys {'on' if fk else 'off'}, {k}, transaction", fk + ["BEGIN", s, "o> BEGIN EXCLUSIVE", "o> ROLLBACK", "DETACH p", "ROLLBACK"], ("alone",)))
# waiting: busy_timeout above zero, the lock stays
W = ["PRAGMA busy_timeout = 40"]
for f in ("main", "p"):
    for how in ("EXCLUSIVE", "IMMEDIATE"):
        for s in (f"SELECT * FROM {f}.{U[f]}", f"INSERT INTO {f}.{U[f]}(a) VALUES (80)", f"DELETE FROM q.log WHERE n IN (SELECT a FROM {f}.{U[f]})", f"INSERT INTO {f}.log SELECT a + 40, c FROM q.t", "SELECT * FROM vc", f"ALTER TABLE {U[f]} RENAME TO made", f"SELECT 1 WHERE 0 AND EXISTS (SELECT 1 FROM {f}.{U[f]})", f"PRAGMA {f}.table_info({U[f]})"):
            add(f"busy_timeout 40, {how} on {f}: {s}", ["CREATE VIEW main.vc AS SELECT 1 AS a"] + W + lock(f, s, how))
            add(f"busy_timeout 40, {how} on {f} after a read: {s}", ["CREATE VIEW main.vc AS SELECT 1 AS a"] + W + [f"SELECT count(*) FROM {f}.{U[f]}"] + lock(f, s, how), ("tx",))
# another connection commits while a statement is between two rows
for f in ("main", "p"):
    u = U[f]; k = X[f]
    big = [f"o>{k} INSERT INTO {u} VALUES (10, 'b'), (11, 'b'), (12, 'b')"]
    for r in (f"SELECT a FROM {f}.{u}", f"SELECT a, (SELECT count(*) FROM {f}.{u}) FROM q.t", f"SELECT x.a FROM {f}.{u} AS x WHERE x.a IN (SELECT a FROM {f}.{u})", f"SELECT a FROM vf"):
        for w in (f"INSERT INTO {u} VALUES (70, 'theirs')", f"DELETE FROM {u}", f"DROP TABLE {u}", f"ALTER TABLE {u} ADD COLUMN zz"):
            pre = big + [f"CREATE VIEW main.vf AS SELECT a FROM {u}"]
            add(f"between two rows of {r}: {w} in {f}", pre + [f"p 1 {r}", "t 1", f"o>{k} {w}", "t 1", f"SELECT count(*) FROM {f}.{u}", "n 1", "f 1", f"SELECT count(*) FROM {f}.{u}"], ("alone",))
            add(f"between two rows, second statement: {r}: {w} in {f}", pre + [f"p 1 {r}", "t 1", f"p 2 {r}", "t 2", f"o>{k} {w}", "n 2", "f 2", f"SELECT count(*) FROM {f}.{u}", "t 1", "n 1", "f 1", f"SELECT count(*) FROM {f}.{u}"], ("alone",))
            add(f"between two rows, BEGIN: {r}: {w} in {f}", pre + [f"p 1 {r}", "t 1", "BEGIN", f"o>{k} {w}", "n 1", "f 1", f"SELECT count(*) FROM {f}.{u}", f"o>{k} {w}", "COMMIT", f"SELECT count(*) FROM {f}.{u}"], ("alone",))
        add(f"between two rows, a write of ours to {f} fails: {r}", pre + [f"p 1 {r}", "t 1", f"INSERT INTO {f}.{u}(a) VALUES (10)", f"SELECT count(*) FROM {f}.{u}", f"o>{k} INSERT INTO {u} VALUES (70, 'theirs')", f"SELECT count(*) FROM {f}.{u}", "n 1", "f 1"], ("alone",))
        add(f"between two rows, a write of ours to {f} succeeds: {r}", pre + [f"p 1 {r}", "t 1", f"INSERT INTO {f}.log VALUES (77, 1)", f"o>{k} INSERT INTO {u} VALUES (70, 'theirs')", f"SELECT count(*) FROM {f}.{u}", "n 1", "f 1"], ("alone",))
# false conditions in stored expressions
ST = {"CHECK": ("CREATE TABLE F.made(a CHECK (0 AND a > 5 OR a < 9))", "INSERT INTO F.made VALUES (3)", "INSERT INTO F.made VALUES (10)"), "CHECK, always false": ("CREATE TABLE F.made(a CHECK (0 AND a > 5))", "INSERT INTO F.made VALUES (3)", "INSERT OR IGNORE INTO F.made VALUES (3)"), "CHECK, missing column": ("CREATE TABLE F.made(a CHECK (0 AND nobody > 5 OR 1))", "INSERT INTO F.made VALUES (3)", "UPDATE F.made SET a = 4"),
 "CHECK, OR 1": ("CREATE TABLE F.made(a CHECK (1 OR a > 5))", "INSERT INTO F.made VALUES (3)", "UPDATE F.made SET a = 4"), "CHECK, OR 1, missing column": ("CREATE TABLE F.made(a CHECK (1 OR nobody > 5))", "INSERT INTO F.made VALUES (3)", "UPDATE F.made SET a = 4"),
 "CHECK, subquery": ("CREATE TABLE F.made(a CHECK (0 AND EXISTS (SELECT 1 FROM t)))", "INSERT INTO F.made VALUES (3)", "SELECT * FROM F.made"), "DEFAULT": ("CREATE TABLE F.made(a, b DEFAULT (0 AND abs(1)))", "INSERT INTO F.made(a) VALUES (3)", "SELECT * FROM F.made"), "DEFAULT, subquery": ("CREATE TABLE F.made(a, b DEFAULT (0 AND EXISTS (SELECT 1 FROM t)))", "INSERT INTO F.made(a) VALUES (3)", "SELECT * FROM F.made"), "DEFAULT, function": ("CREATE TABLE F.made(a, b DEFAULT (0 AND nofunction(1)))", "INSERT INTO F.made(a) VALUES (3)", "SELECT * FROM F.made"),
 "partial index": ("CREATE INDEX F.made ON N(c) WHERE 0 AND c > 'a'", "INSERT INTO F.N VALUES (60, 'z')", "SELECT a FROM F.N WHERE 0 AND c > 'a'"), "partial index, missing column": ("CREATE INDEX F.made ON N(c) WHERE 0 AND nobody > 'a'", "INSERT INTO F.N VALUES (60, 'z')", "PRAGMA F.integrity_check"), "partial index, OR 1": ("CREATE UNIQUE INDEX F.made ON N(a) WHERE 1 OR c > 'a'", "INSERT INTO F.N VALUES (60, 'z')", "SELECT a FROM F.N WHERE a = 60"), "partial index, used": ("CREATE INDEX F.made ON N(c) WHERE c > 'a' AND 1", "INSERT INTO F.N VALUES (60, 'z')", "SELECT a FROM F.N WHERE c > 'a' AND 1 AND c = 'z'"),
 "generated column": ("CREATE TABLE F.made(a, b AS (0 AND a > 1))", "INSERT INTO F.made(a) VALUES (3)", "SELECT * FROM F.made"), "generated column, missing column": ("CREATE TABLE F.made(a, b AS (0 AND nobody > 1))", "INSERT INTO F.made(a) VALUES (3)", "SELECT * FROM F.made")}
for k, lines in ST.items():
    for f in ("main", "p"): add(f"a false condition in a {k}, {f}", [x.replace("F.", f + ".").replace("ON N(", f"ON {U[f]}(").replace(".N ", f".{U[f]} ").replace(f"{f}.N", f"{f}.{U[f]}") for x in lines] + [f"SELECT sql FROM {f}.sqlite_schema WHERE name = 'made'", f"PRAGMA {f}.integrity_check"])
if __name__ == "__main__":
    for mode in ("wal", "delete"):
        for n, lines, txs in out:
            for tx in txs: emit(n, mode, lines, tx)
