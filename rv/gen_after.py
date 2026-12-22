"""gen_after.py : after every kind of statement has ended, also with an error, another connection can write main and p, and no read is left (a TRUNCATE checkpoint is not busy).
The statements are those of gen_plain.py, and some that fail at different points."""
import re
src = open("rv/gen_plain.py").read().split("print_ = []")[0]
exec(src)
E = ["SELECT * FROM p.missing", "SELECT missing FROM p.t", "SELECT abs(-9223372036854775807 - a) FROM p.t", "INSERT INTO p.u VALUES (10, 'new'), (1, 'dup')", "INSERT OR FAIL INTO p.u VALUES (10, 'new'), (1, 'dup')", "INSERT OR ROLLBACK INTO p.u VALUES (10, 'new'), (1, 'dup')", "INSERT INTO p.ck VALUES (-1, 2)", "INSERT INTO z SELECT a, abs(-9223372036854775807 - a) FROM p.t", "INSERT INTO p.c VALUES (4, 77)",
     "DELETE FROM p.par", "UPDATE p.u SET a = 1", "CREATE UNIQUE INDEX p.bad ON c(1)", "CREATE TABLE p.t(a)", "CREATE TABLE n AS SELECT abs(-9223372036854775807 - a) FROM p.t", "CREATE TABLE n AS SELECT * FROM p.missing", "CREATE TABLE p.n AS SELECT abs(-9223372036854775807 - a) FROM z", "INSERT INTO mu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT abs(-9223372036854775807 - a) FROM p.t)",
     "INSERT INTO mu VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET b = (SELECT max(missing) FROM p.t)", "ALTER TABLE p.t RENAME TO u", "ALTER TABLE p.t DROP COLUMN a", "ALTER TABLE p.missing RENAME TO n", "DROP TABLE p.missing", "DROP INDEX p.sqlite_autoindex_u_1", "REINDEX p.missing", "ANALYZE p.missing", "DETACH main", "ATTACH 'DIR/p.db' AS p", "ATTACH (SELECT abs(-9223372036854775807 - a) FROM p.t) AS o", "SELECT * FROM pragma_foreign_key_check((SELECT 'missing'))",
     "COMMIT", "ROLLBACK", "RELEASE nothing", "INSERT INTO p.sqlite_master VALUES (1, 2, 3, 4, 5)", "UPDATE p.vw SET a = 1", "INSERT INTO p.t VALUES (1, 2) RETURNING abs(-9223372036854775807 - a)", "VACUUM p INTO (SELECT abs(-9223372036854775807 - a) FROM p.t)"]
P2 = [q for q in P if "9223" not in q]
for jm in ("wal", "delete"):
    for mw in ("wal", "delete"):
        base = [f"o> PRAGMA journal_mode = {jm}"] + ["o> " + x for x in P2] + ["o!", f"PRAGMA journal_mode = {mw}"] + M + ["PRAGMA foreign_keys = ON", "ATTACH 'DIR/p.db' AS p", "INSERT INTO p.t VALUES (1, 'x')"]
        free = ["o> BEGIN EXCLUSIVE", "o> INSERT INTO v VALUES (60, 'o')", "o> COMMIT", "o> PRAGMA wal_checkpoint(TRUNCATE)", "o>m BEGIN EXCLUSIVE", "o>m INSERT INTO z VALUES (60, 'o')", "o>m COMMIT", "o>m PRAGMA wal_checkpoint(TRUNCATE)"]
        for q in S + E:
            if q in ("BEGIN", "BEGIN IMMEDIATE", "BEGIN EXCLUSIVE", "SAVEPOINT s1"): continue
            hows = {"ended": [q] + free, "prepared, not reset": ["p 1 " + q, "n 1"] + free + ["r 1", "f 1"] + free, "one row, reset": ["p 1 " + q, "t 1", "r 1"] + free, "tx, COMMIT": ["BEGIN", q, "COMMIT"] + free, "tx, ROLLBACK": ["BEGIN", q, "ROLLBACK"] + free,
                    "p locked": ["o> BEGIN EXCLUSIVE", q, "o> ROLLBACK"] + free, "main locked": ["o>m BEGIN EXCLUSIVE", q, "o>m ROLLBACK"] + free, "both locked, prepared": ["p 1 " + q, "o> BEGIN EXCLUSIVE", "o>m BEGIN EXCLUSIVE", "t 1", "o> ROLLBACK", "o>m ROLLBACK"] + free + ["f 1"] + free}
            for hn, h in hows.items():
                print(f"=== after:{q} | {hn} [{jm}, main {mw}]"); print("\n".join(base + h))
