"""gen.py KIND SEED COUNT : random scripts for att.
reads: the first connection only reads p and q (any mode, transactions, open iterators).
writes: it writes too, in autocommit or a transaction; rollback journal.
walwrites: the same with p in WAL mode (#506 differs here).
twice: p.db attached as p and as r. main: p.db is ... attached and also written by several."""
import random, sys
kind, seed, count = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
for n in range(count):
    r = random.Random(f"{kind}{seed + n}")
    L = [f"=== {kind}:{seed + n}"]
    wal = {'reads': r.random() < .5, 'writes': False, 'walwrites': True, 'twice': r.random() < .4, 'twiceread': r.random() < .4}[kind]
    L += ["o> CREATE TABLE t(a, b)", "o> CREATE TABLE u(a INTEGER PRIMARY KEY, b)", "o> CREATE TABLE v(a, b)", "o> INSERT INTO t VALUES (1, 'one'), (2, 'two'), (3, 'three')",
          "o> INSERT INTO u VALUES (1, 'u1'), (2, 'u2'), (3, 'u3')", "o> INSERT INTO v VALUES (9, 'v')"]
    if wal: L += ["o> PRAGMA journal_mode = WAL"]
    L += ["o!", "o>q CREATE TABLE t(a, b)", "o>q CREATE TABLE u(a INTEGER PRIMARY KEY, b)", "o>q INSERT INTO t VALUES (11, 'q1'), (12, 'q2')", "o>q INSERT INTO u VALUES (1, 'x')"]
    if kind == 'reads' and r.random() < .3: L += ["o>q PRAGMA journal_mode = WAL"]
    L += ["o!q", "CREATE TABLE z(a, b)", "INSERT INTO z VALUES (1, 'z1'), (2, 'z2')", "ATTACH 'DIR/p.db' AS p"]
    two = r.random() < .5
    if two: L += ["ATTACH 'DIR/q.db' AS q"]
    al = ["p"] + (["q"] if two else [])
    if kind in ('twice','twiceread'): L += ["ATTACH 'DIR/p.db' AS r"]; al += ["r", "p"]
    if False: L += ["CREATE TEMP VIEW tv AS SELECT t.a, u.b FROM p.t t LEFT JOIN p.u u ON t.a = u.a"]
    if kind not in ('reads','twiceread') and r.random() < .2: L += ["CREATE TEMP TRIGGER tr AFTER INSERT ON main.z BEGIN INSERT INTO p.v VALUES (new.a, 'tr'); END"]
    def sel():
        s = r.choice(al)
        return r.choice([f"SELECT * FROM {s}.t", f"SELECT a FROM {s}.t WHERE a > {r.randint(0,3)}", f"SELECT * FROM {s}.u", f"SELECT b FROM {s}.u WHERE a = {r.randint(1,4)}",
            f"SELECT count(*) FROM {s}.t", f"SELECT z.a, t.b FROM main.z z, {s}.t t WHERE t.a >= z.a", f"SELECT (SELECT max(a) FROM {s}.t), a FROM main.z", "SELECT * FROM z", "SELECT 1",
            f"SELECT a FROM {s}.t UNION ALL SELECT a FROM main.z", f"SELECT * FROM {s}.v", f"SELECT name FROM {s}.sqlite_master ORDER BY name",
            f"SELECT * FROM {s}.t ORDER BY a DESC", f"SELECT x.a FROM {s}.t x JOIN {r.choice(al)}.u y ON x.a = y.a", f"PRAGMA {s}.user_version", f"PRAGMA {s}.table_info(t)",
            f"SELECT count(*) FROM pragma_table_info('t', '{s}')", f"WITH c AS (SELECT a FROM {s}.t) SELECT sum(a) FROM c", f"SELECT EXISTS(SELECT 1 FROM {s}.t WHERE a = {r.randint(1,9)})", f"PRAGMA {s}.integrity_check"])
    def wr(pre):
        a = r.randint(1, 9)
        return r.choice([f"INSERT INTO {pre}t VALUES ({a}, 'w{r.randint(1,99)}')", f"INSERT INTO {pre}t(a) VALUES ({a})", f"UPDATE {pre}t SET b = 'x{r.randint(1,99)}' WHERE a <= {a}", f"DELETE FROM {pre}t WHERE a = {a}",
            f"INSERT OR REPLACE INTO {pre}u VALUES ({a}, 'r{r.randint(1,99)}')", f"INSERT INTO {pre}u VALUES ({a}, 'i')", f"UPDATE {pre}u SET a = a + 10 WHERE a = {a}", f"DELETE FROM {pre}u"])
    def ddl():
        return r.choice(["DROP TABLE t", "CREATE TABLE other(b, c)", "CREATE UNIQUE INDEX i ON t(a)", "CREATE INDEX j ON t(b)", "ALTER TABLE t ADD COLUMN c DEFAULT 5", "CREATE TABLE t(b, a)", "DROP TABLE v",
            "DROP INDEX i", "PRAGMA user_version = %d" % r.randint(1, 9), "CREATE TRIGGER g AFTER INSERT ON t BEGIN INSERT INTO v VALUES (new.a, 'g'); END", "VACUUM", "ALTER TABLE u RENAME COLUMN b TO c", "INSERT INTO other VALUES ('theirs', 1)",
            "INSERT INTO t(a) WITH RECURSIVE n(i) AS (SELECT 100 UNION ALL SELECT i+1 FROM n WHERE i < 900) SELECT i FROM n"])
    for _ in range(r.randint(6, 22)):
        x = r.random(); k = r.randint(1, 3)
        own = r.choice(al) + "."
        if x < .13: L.append(f"p {k} " + (sel() if kind in ('reads','twiceread') or r.random() < .6 else wr(own)))
        elif x < .28: L.append(f"t {k}")
        elif x < .38: L.append(f"n {k}")
        elif x < .43: L.append(f"r {k}")
        elif x < .45: L.append(f"f {k}")
        elif x < .55: L.append(sel())
        elif x < .63: L.append(r.choice(["BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT s", "RELEASE s", "ROLLBACK TO s", "BEGIN", "COMMIT"]))
        elif x < .65: L.append(r.choice(["DETACH p", "ATTACH 'DIR/p.db' AS p", "DETACH q"]))
        elif x < .73 and kind not in ('reads', 'twiceread'): L.append(r.choice([wr(own), wr(own), "INSERT INTO z VALUES (5, 'z')", f"INSERT INTO z SELECT a, b FROM {own}t", f"CREATE TABLE {own}n{r.randint(1,9)}(a)"]))
        else:
            o = r.choice(["o>", "o>", "x>"]) + ("q" if two and r.random() < .25 else "") + " "
            y = r.random()
            L.append(o + (wr("") if y < .5 else ddl() if y < .78 else r.choice(["BEGIN", "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "COMMIT", "ROLLBACK", "SELECT count(*) FROM t"])))
            if r.random() < .25: L.append(o[0] + "!" + ("q" if "q" in o else ""))
    if r.random() < .3: L.append("close")
    print("\n".join(L))
