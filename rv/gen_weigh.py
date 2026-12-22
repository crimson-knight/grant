"""gen_weigh.py : how much the faults left on 7ddf2e31 cost: the check of a column after a DROP, its page reused, and pragma_optimize('1')."""
ch = {"drop": ["DROP TABLE child"], "drop, page used again": ["DROP TABLE child", "CREATE TABLE stranger(x REFERENCES gone)", "INSERT INTO stranger VALUES (5), (6), (7)"], "drop, index there now": ["DROP TABLE child", "CREATE TABLE s2(x)", "CREATE INDEX s2i ON s2(x)", "INSERT INTO s2 VALUES (5), (6)"],
      "made again": ["DROP TABLE child", "CREATE TABLE stranger(x)", "INSERT INTO stranger VALUES (5), (6)", "CREATE TABLE child(y, x REFERENCES gone)", "INSERT INTO child VALUES (1, 8)"], "column added": ["ALTER TABLE child ADD COLUMN z REFERENCES gone DEFAULT NULL", "INSERT INTO child VALUES (4, 4)"], "rows": ["INSERT INTO child VALUES (3)"], "nothing": []}
fk = {"column": "SELECT f.* FROM named, pragma_foreign_key_check(n) f", "expression": "SELECT f.* FROM pragma_foreign_key_check('chi'||'ld') f", "constant": "SELECT f.* FROM pragma_foreign_key_check('child') f", "pragma": "PRAGMA foreign_key_check(child)"}
for jm in ("delete", "wal"):
    for closed in ("closed", "open"):
        for second in ("in both files", "in the first file"):
            files = ["", "q"]
            base = []
            for f in files:
                base += [f"o>{f} PRAGMA journal_mode = {jm}"] + ([f"o>{f} CREATE TABLE child(x REFERENCES gone)", f"o>{f} INSERT INTO child VALUES (1)"] if f == "" or second == "in both files" else [f"o>{f} CREATE TABLE child2(x)"]) + ([f"o!{f}"] if closed == "closed" else [])
            base += ["CREATE TABLE named(n)", "INSERT INTO named VALUES ('child')", "ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
            for fn, s in fk.items():
                for cn, c in ch.items():
                    for how in ("after reading", "first use", "tx", "after reading both"):
                        L = list(base)
                        if how.startswith("after"): L += [s]
                        if how == "after reading both": L += ["SELECT * FROM p.child", "SELECT * FROM q.child", s]
                        if how == "tx": L += [s, "BEGIN"]
                        L += [f"o> {q}" for q in c] + (["o>q INSERT INTO child VALUES (2)"] if second == "in both files" else []) + [s, s] + (["COMMIT", s] if how == "tx" else [])
                        print(f"=== weigh:{fn} {cn} {second} {how} [{jm} {closed}]"); print("\n".join(L))
        for q in ("SELECT * FROM pragma_optimize('1')", "SELECT * FROM pragma_optimize(1)", "SELECT * FROM pragma_optimize('0x10002')", "SELECT * FROM pragma_optimize", "PRAGMA optimize", "PRAGMA optimize(1)", "SELECT * FROM pragma_optimize('0')", "SELECT * FROM pragma_optimize('16')"):
            for stat in (0, 1):
                for how in ("run", "prepared", "after a read"):
                    print(f"=== weigh:{q} {how} [{jm} {closed}{' stat' if stat else ''}]")
                    print(f"o> PRAGMA journal_mode = {jm}\no> CREATE TABLE child(x)\no> CREATE INDEX ci ON child(x)\no> INSERT INTO child VALUES (1), (2)")
                    if stat: print("o> ANALYZE")
                    if closed == "closed": print("o!")
                    print("CREATE TABLE z(a, b)\nATTACH 'DIR/p.db' AS p")
                    if how == "after a read": print("SELECT * FROM p.child WHERE x = 1")
                    print(f"p 1 {q}\nn 1" if how == "prepared" else q); print(q)
