"""gen_files.py SEED COUNT [quiet] : one connection writes main, p and q in transactions with savepoints, while others use the same files.
quiet: no other connection writes, so that every difference is in the savepoints and the COMMIT."""
import random, sys
seed, count, quiet = int(sys.argv[1]), int(sys.argv[2]), len(sys.argv) > 3
for n in range(count):
    r = random.Random(f"files{quiet}{seed + n}")
    L = [f"=== files{' quiet' if quiet else ''}:{seed + n}"]
    for f in ("", "q"):
        L += [f"o>{f} CREATE TABLE t(a, b)", f"o>{f} CREATE TABLE u(a INTEGER PRIMARY KEY, b UNIQUE)", f"o>{f} CREATE TABLE v(a, b)", f"o>{f} CREATE TABLE v_{f or 'p'}(a, b)", f"o>{f} CREATE TABLE k(a INTEGER PRIMARY KEY, u REFERENCES u(a) {r.choice(['', 'ON DELETE CASCADE', 'DEFERRABLE INITIALLY DEFERRED'])})",
              f"o>{f} INSERT INTO t VALUES (1, 'one'), (2, 'two'), (3, 'three')", f"o>{f} INSERT INTO u VALUES (1, 'u1'), (2, 'u2'), (3, 'u3')", f"o>{f} INSERT INTO k VALUES (1, 1), (2, 2)"]
        if r.random() < .5: L += [f"o>{f} PRAGMA journal_mode = WAL"]
        L += [f"o!{f}"]
    L += ["CREATE TABLE z(a, b)", "CREATE TABLE t(a, b)", "CREATE TABLE u(a INTEGER PRIMARY KEY, b UNIQUE)", "CREATE TABLE v(a, b)", "CREATE TABLE v_main(a, b)", "INSERT INTO z VALUES (1, 'z1'), (2, 'z2')", "INSERT INTO t VALUES (1, 'm1')", "INSERT INTO u VALUES (1, 'mu1')"]
    if r.random() < .5: L += ["PRAGMA journal_mode = WAL"]
    if r.random() < .3: L += ["PRAGMA foreign_keys = ON"]
    if r.random() < .15: L += ["PRAGMA cache_size = 5"]
    L += ["ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
    if r.random() < .35:
        x, y = r.sample(["main", "p", "q"], 2)
        L += [f"CREATE TEMP TRIGGER tr AFTER {r.choice(['INSERT', 'DELETE', 'UPDATE'])} ON {x}.t BEGIN INSERT INTO v_{y} VALUES ({r.randint(1,9)}, 'tr'); END"]
    if r.random() < .3:
        x, y = r.sample(["p", "q", "main"], 2)
        if x == "main": L += ["CREATE TABLE k(a INTEGER PRIMARY KEY, u REFERENCES u(a) ON DELETE CASCADE)", "INSERT INTO k VALUES (1, 1)"]
        extra = r.choice(["", "", "", "SELECT RAISE(ABORT, 'no'); "])
        L += [f"CREATE TEMP TRIGGER tk AFTER {r.choice(['DELETE', 'DELETE', 'UPDATE', 'INSERT'])} ON {x}.k BEGIN INSERT INTO v_{y} VALUES (77, 'tk'); {extra}END"]
    if r.random() < .1: L += ["CREATE TEMP TABLE w(a, b)"]
    db = lambda: r.choice(["main", "p", "q"])
    def sel():
        s = db()
        return r.choice([f"SELECT * FROM {s}.t", f"SELECT * FROM {s}.u", f"SELECT count(*) FROM {s}.v", f"SELECT x.a, y.b FROM {s}.t x, {db()}.u y WHERE x.a = y.a", "SELECT 1", f"SELECT name FROM {s}.sqlite_master ORDER BY name"])
    def wr(pre):
        a = r.randint(1, 6); v = r.randint(1, 5)
        return r.choice([f"INSERT INTO {pre}t VALUES ({a}, 'w{v}')", f"INSERT INTO {pre}t VALUES ({a}, 'w{v}')", f"UPDATE {pre}t SET b = 'x{v}' WHERE a <= {a}", f"DELETE FROM {pre}t WHERE a = {a}",
            f"INSERT {r.choice(['', 'OR REPLACE ', 'OR IGNORE ', 'OR FAIL ', 'OR ROLLBACK ', 'OR ABORT '])}INTO {pre}u VALUES ({a}, 'u{v}'), ({a+1}, 'u{v+1}')", f"UPDATE {pre}u SET b = 'u{v}' WHERE a >= {a}",
            f"DELETE FROM {pre}u WHERE a = {a}", f"INSERT INTO {pre}v WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 600) SELECT i, 'long row {v}' FROM n", f"DELETE FROM {pre}v"])
    def own():
        s = db(); x = r.random()
        if x < .72: return wr(s + ".")
        if x < .84: return f"INSERT INTO {s}.t SELECT a, b FROM {db()}.u"
        if x < .87: return f"INSERT INTO {s}.k VALUES ({r.randint(3,9)}, {r.randint(1,9)})"
        return r.choice([f"CREATE TABLE {s}.n{r.randint(1,3)}(a)", f"DROP TABLE {s}.n{r.randint(1,3)}", f"CREATE INDEX {s}.i ON t(a)", f"DROP INDEX {s}.i", f"ALTER TABLE {s}.v ADD COLUMN c", f"REINDEX {s}.u", "ANALYZE", f"ANALYZE {s}", f"DROP TABLE {s}.v", f"DROP TABLE {s}.u", f"DROP TABLE {s}.u", f"DROP TABLE {s}.k", "INSERT INTO temp.w VALUES (1, 2)"])
    others = {"o": "", "x": r.choice(["", "q", "m"]), "y": r.choice(["q", "m"])}
    for _ in range(r.randint(8, 26)):
        x = r.random(); k = r.randint(1, 2)
        if x < .06: L.append(f"p {k} " + (sel() if r.random() < .6 else wr(db() + ".") + r.choice(["", " RETURNING a"])))
        elif x < .13: L.append(f"t {k}")
        elif x < .17: L.append(f"n {k}")
        elif x < .20: L.append(r.choice([f"r {k}", f"f {k}"]))
        elif x < .28: L.append(sel())
        elif x < .54: L.append(r.choice(["BEGIN", "BEGIN", "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "COMMIT", "COMMIT", "ROLLBACK"] + [f"{w} {s}" for w in ("SAVEPOINT", "SAVEPOINT", "RELEASE", "ROLLBACK TO") for s in ("s", "s2", "s3")]))
        elif x < .56: L.append(r.choice(["DETACH q", "ATTACH 'DIR/q.db' AS q", "PRAGMA foreign_keys = ON", "PRAGMA main.user_version = 3", "PRAGMA defer_foreign_keys = ON"]))
        elif x < .84 or quiet: L.append(own())
        else:
            c = r.choice("oxy"); f = others[c]; y = r.random()
            L.append(f"{c}>{f} " + (wr("") if y < .45 else r.choice(["DROP TABLE v", "CREATE TABLE other(b, c)", "CREATE INDEX j ON t(b)", "ALTER TABLE t ADD COLUMN c DEFAULT 5"]) if y < .55 else r.choice(["BEGIN", "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "COMMIT", "COMMIT", "ROLLBACK", "SELECT count(*) FROM t"])))
            if r.random() < .2: L.append(f"{c}!{f}")
    L += ["SELECT count(*) FROM v_main", "SELECT count(*) FROM v_p", "SELECT count(*) FROM v_q"]
    if r.random() < .3: L.append("close")
    print("\n".join(L))
