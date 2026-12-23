"""gen_extra.py : the places that gen_places.py does not reach (found while its results were read)."""
from gen_places import setup, probes, ends, X, vx, VW
def emit(name, mode, lines, tx):
    if tx == "ends": body = lines
    else: body = (["BEGIN"] if tx == "tx" else []) + lines
    print("\n".join([f"=== {name} | {tx} | none [{mode}]"] + setup(mode) + body + probes(mode, tx == "tx") + ends()))
def lock(x, s, how="EXCLUSIVE"): return [f"h>{X[x]} BEGIN {how}", s, f"h>{X[x]} ROLLBACK", s]
out = []
def add(n, lines, txs=("alone", "tx")): out.append((n, lines, txs))
TV = ["CREATE TEMP TABLE vx(a INTEGER PRIMARY KEY, c)", "INSERT INTO temp.vx VALUES (1, 's'), (2, 's2'), (3, 's3')"]
USES = ["SELECT count(*) FROM vx", "SELECT 's' IN (SELECT c FROM vx)", "SELECT (1, 's') IN vx", "SELECT count(*) FROM vx AS x, vx AS y", "DELETE FROM main.log WHERE n IN (SELECT a FROM vx)", "UPDATE main.log SET d = (SELECT count(*) FROM vx)", "INSERT INTO main.log SELECT a + 10, c FROM vx", "UPDATE main.log SET d = (SELECT count(log.n) FROM (SELECT count(log.d) AS k, c FROM vx) GROUP BY c LIMIT 1)"]
TARGETS = ["INSERT INTO TT VALUES (9, 'n')", "UPDATE TT SET c = 'n' WHERE a = 1", "DELETE FROM TT WHERE a = 1", "INSERT INTO TT VALUES (1, 'n') ON CONFLICT(a) DO UPDATE SET c = 'u'", "CREATE INDEX SS.made ON vx(c)", "ALTER TABLE TT ADD COLUMN z", "DROP TABLE TT", "ANALYZE TT", "REINDEX TT", "PRAGMA SS.table_info(vx)", "PRAGMA SS.index_list(vx)", "CREATE TRIGGER SS.made AFTER INSERT ON vx BEGIN SELECT 1; END"]
for over in ("only_m", "only_p"):
    V = [VW(over)]
    for s in USES: add(f"extra: a TEMP table hides main's view over {over}: {s}", TV + V + [s])
    for f in ("p", "q", "temp"):
        for t in TARGETS:
            if f == "temp" and "TRIGGER" in t: continue
            s = t.replace("TT", f"{f}.vx").replace("SS", f); add(f"extra: target {f}.vx beside main's view over {over}: {t}", (TV if f == "temp" else vx(f)) + V + [s, f"SELECT * FROM {f}.vx"])
    for t in TARGETS[:4]: add(f"extra: target vx, TEMP hides main's view over {over}: {t}", TV + V + [t.replace("TT", "vx"), "SELECT * FROM temp.vx"])
FALSE = {"DELETE": "DELETE FROM main.log WHERE 0 AND n IN (SELECT a FROM R)", "UPDATE": "UPDATE main.log SET d = 1 WHERE EXISTS (SELECT 1 FROM R) AND 0", "INSERT SELECT": "INSERT INTO main.log SELECT 9, 9 WHERE 0 AND EXISTS (SELECT 1 FROM R)", "DO UPDATE WHERE": "INSERT INTO main.log VALUES (1, 1) ON CONFLICT(n) DO UPDATE SET d = 9 WHERE 0 AND EXISTS (SELECT 1 FROM R)",
 "ON": "SELECT count(*) FROM main.log JOIN main.t ON 0 AND EXISTS (SELECT 1 FROM R)", "HAVING": "SELECT count(*) FROM main.log GROUP BY n HAVING 0 AND EXISTS (SELECT 1 FROM R)", "result column": "SELECT 0 AND EXISTS (SELECT 1 FROM R)", "SET": "UPDATE main.log SET d = (0 AND EXISTS (SELECT 1 FROM R))", "SELECT, right": "SELECT 1 WHERE EXISTS (SELECT 1 FROM R) AND 0", "three terms": "SELECT 1 WHERE 0 AND 1 AND EXISTS (SELECT 1 FROM R)", "OR 1": "SELECT 1 WHERE 1 OR EXISTS (SELECT 1 FROM R)", "FALSE": "SELECT 1 WHERE FALSE AND EXISTS (SELECT 1 FROM R)", "NOT 1": "SELECT 1 WHERE NOT 1 AND EXISTS (SELECT 1 FROM R)", "abs": "SELECT 1 WHERE 0 AND abs(1) = (SELECT a FROM R)", "aggregate": "SELECT count(*) FROM main.log WHERE 0 AND n = (SELECT max(a) FROM R)"}
for k, s in FALSE.items():
    for r in ("p.only_p", "only_p", "p.nobody", "nobody"): add(f"extra: a false condition, {k}, {r}", [s.replace("R)", r + ")")])
    add(f"extra: a false condition, {k}, p locked", lock("p", s.replace("R)", "p.only_p)")))
add("extra: a false condition, trigger WHEN", ["CREATE TEMP TRIGGER tr AFTER INSERT ON main.log WHEN 0 AND EXISTS (SELECT 1 FROM p.only_p) BEGIN SELECT 1; END", "INSERT INTO main.log VALUES (50, 1)"])
for a in ("main", "p", "q"):
    for b in ("main", "p", "q"):
        for w in (f"INSERT INTO only_X VALUES (70, 'theirs')", "UPDATE only_X SET c = 'theirs'", "ALTER TABLE only_X ADD COLUMN zz"):
            u = {"main": "only_m", "p": "only_p", "q": "only_q"}[b]; r = f"SELECT * FROM {b}.{u}"
            add(f"extra: two reads of {b} beside an open SELECT of {a}: {w}", [f"p 3 SELECT n FROM {a}.log", "t 3", r, f"o>{X[b]} {w.replace('only_X', u)}", r, f"INSERT INTO {b}.{u}(a) VALUES (80)", "n 3", "f 3", r], ("alone",))
            add(f"extra: two reads of {b} beside an open SELECT of {a}, prepared: {w}", [f"p 3 SELECT n FROM {a}.log", "t 3", f"p 1 {r}", "n 1", f"o>{X[b]} {w.replace('only_X', u)}", "n 1", "f 1", "n 3", "f 3", r], ("alone",))
for f in ("p", "q"):
    add(f"extra: a TEMP trigger on t, {f}.t written", ["CREATE TEMP TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO main.seen VALUES (1); END"] + lock("main", f"INSERT INTO {f}.t VALUES (9, 'x')"))
    add(f"extra: a TEMP trigger on only_p, {f} written while p is locked", ["CREATE TEMP TRIGGER tr AFTER INSERT ON only_p BEGIN SELECT 1; END"] + lock("p", f"INSERT INTO q.t VALUES (9, 'x')"))
    for s in (f"PRAGMA {f}.max_page_count", f"PRAGMA {f}.secure_delete", f"PRAGMA {f}.page_size", f"PRAGMA {f}.locking_mode", f"PRAGMA {f}.journal_size_limit", f"PRAGMA {f}.mmap_size", f"PRAGMA {f}.wal_autocheckpoint", f"VACUUM {f} INTO 'DIR/copy.db'", f"SELECT * FROM pragma_max_page_count('{f}')"): add(f"extra: {s}, locked", lock(f, s))
    add(f"extra: PRAGMA {f}.max_page_count after growth", [f"PRAGMA {f}.max_page_count = 1", f"o>{X[f]} CREATE TABLE big(x)", f"o>{X[f]} INSERT INTO big VALUES (zeroblob(20000))", f"PRAGMA {f}.max_page_count"])
for s in ("SELECT * FROM only_p('x')", "SELECT * FROM p.json_each('[1]')", "SELECT * FROM t(1)", "SELECT * FROM p.t(1)"): add(f"extra: table function {s}", [s] + lock("p", s))
for s in ("INSERT INTO main.log VALUES (20, 1) RETURNING (WITH t AS (SELECT 5 AS a) SELECT a FROM t)", "INSERT INTO main.log VALUES (20, 1) RETURNING (SELECT count(*) FROM p.log)", "DELETE FROM main.log RETURNING (WITH log AS (SELECT 5 AS a) SELECT a FROM log)", "UPDATE main.log SET d = 1 RETURNING (SELECT count(*) FROM log)"): add(f"extra: RETURNING: {s}", lock("p", s))
for f in ("main", "p"):
    u = {"main": "only_m", "p": "only_p"}[f]; k = X[f]
    for s in (f"SELECT * FROM {f}.{u}", f"INSERT INTO {f}.{u}(a) VALUES (80)", f"DELETE FROM main.log WHERE n IN (SELECT a FROM {f}.{u})"):
        for to in ("wal", "delete"): add(f"extra: another connection changes the journal of {f} to {to}: {s}", [f"p 1 {s}", "n 1", f"o>{k} PRAGMA journal_mode = {to}", f"o>{k} DELETE FROM {u}", "n 1", "f 1", f"SELECT * FROM {f}.{u}"], ("alone",))
    add(f"extra: CREATE TABLE AS over a name that another connection drops, {f}", [f"p 1 CREATE TABLE {f}.{u} AS SELECT * FROM q.t", f"o>{k} DROP TABLE {u}", "n 1", "f 1", f"SELECT * FROM {f}.{u}"])
add("extra: main gets a table of the name p has", ["p 1 SELECT * FROM only_p", "n 1", "o>m CREATE TABLE only_p(a, b)", "o>m INSERT INTO only_p VALUES (9, 'm')", "n 1", "f 1"])
add("extra: main gets a table of the name p has, a write reads it", ["p 1 DELETE FROM q.log WHERE n IN (SELECT a FROM only_p)", "o>m CREATE TABLE only_p(a, b)", "o>m INSERT INTO only_p VALUES (3, 'm')", "n 1", "f 1"])
add("extra: main gets a view of the name p has", ["p 1 SELECT count(*) FROM only_p", "n 1", "o>m CREATE VIEW only_p AS SELECT 1 AS a", "n 1", "f 1"])
add("extra: p gets a table that hides q's", ["p 1 DELETE FROM only_q", "o> CREATE TABLE only_q(a)", "o> INSERT INTO only_q VALUES (1)", "n 1", "f 1"])
for s in ("ALTER TABLE only_p RENAME TO o9", "DROP TABLE only_p", "CREATE INDEX made ON only_p(c)", "ALTER TABLE p.only_p RENAME TO o9", "INSERT INTO only_p VALUES (9, 9)", "SELECT * FROM only_p"):
    for how in (["o> DROP TABLE only_p", s], [f"p 1 {s}", "o> DROP TABLE only_p", "n 1", "f 1"], [s.replace("only_p", "nobody")]):
        out.append((f"extra: a table is dropped, then ROLLBACK TO: {s}, {['before', 'after the prepare', 'never there'][len(how) // 2 if len(how) > 1 else 0] if len(how) > 1 else 'never there'}", ["BEGIN", "SAVEPOINT s"] + how + ["o> BEGIN IMMEDIATE", "o> ROLLBACK", "ROLLBACK TO s", "o> BEGIN IMMEDIATE", "o> ROLLBACK", "DETACH p", "ROLLBACK", "o> BEGIN IMMEDIATE", "o> ROLLBACK", "DETACH p"], ("ends",)))
import re
for f in ("p", "q"):
    t = {"p": "only_p", "q": "only_q"}[f]
    for how in ("INSERT INTO F.log VALUES (50, 1)", "UPDATE F.log SET d = 5 WHERE n = 1"):
        for body in ("INSERT INTO seen SELECT count(*) FROM only_m", "INSERT INTO seen SELECT 0 WHERE 0 AND EXISTS (SELECT 1 FROM only_m)", "DELETE FROM kid WHERE id IN (SELECT a FROM vx)"):
            add(f"extra: trigger in {f} fired late or directly: {how}: {body}", vx(f) + [VW("only_m"), f"CREATE TRIGGER {f}.tr AFTER {how[:6]} ON log BEGIN {body}; END"] + lock("main", how.replace("F.", f + ".")))
if __name__ == "__main__":
    for mode in ("wal", "delete"):
        for n, lines, txs in out:
            for tx in txs: emit(n.replace("|", "or"), mode, lines, tx)
