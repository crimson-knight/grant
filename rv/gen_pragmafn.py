"""gen_pragmafn.py : every pragma_...() function with a schema argument, beside PRAGMA schema.name(argument). The same names are in main, p and q with other contents."""
def make(pre, d, n):
    kid = {1: "(1, 1)", 2: "(1, 1), (2, 9)", 3: "(1, 1), (2, 1), (3, 8), (4, 7)"}[n]
    return [f"{pre}CREATE TABLE {d}par(id INTEGER PRIMARY KEY)", f"{pre}INSERT INTO {d}par VALUES (1)", f"{pre}CREATE TABLE {d}c(id INTEGER PRIMARY KEY, x REFERENCES par(id){''.join(f', z{i}' for i in range(n))})", f"{pre}INSERT INTO {d}c(id, x) VALUES {kid}", f"{pre}CREATE INDEX {d}ci ON c(x{', z1' if n == 2 else ''})", f"{pre}CREATE TABLE {d}only{n}(a, b REFERENCES par(id))", f"{pre}INSERT INTO {d}only{n} VALUES (1, 5)", f"{pre}CREATE INDEX {d}i_only{n} ON only{n}(b)"]
base = make("", "main.", 1) + make("o> ", "", 2) + ["o> PRAGMA user_version = 22", "o> PRAGMA application_id = 222"] + make("o>q ", "", 3) + ["o>q PRAGMA user_version = 33", "o>q PRAGMA application_id = 333", "o!", "o!q", "PRAGMA user_version = 11", "ATTACH 'DIR/p.db' AS p", "ATTACH 'DIR/q.db' AS q"]
arg = {"table_info": "c", "table_xinfo": "c", "index_list": "c", "index_info": "ci", "index_xinfo": "ci", "foreign_key_list": "c", "foreign_key_check": "c", "integrity_check": "c", "quick_check": "c", "table_list": "c"}
none = ["user_version", "application_id", "page_count", "schema_version", "freelist_count", "journal_mode", "encoding", "page_size", "table_list", "foreign_key_check", "integrity_check", "quick_check", "auto_vacuum", "cache_size", "synchronous", "data_version", "optimize", "max_page_count", "locking_mode"]
for f, a in arg.items():
    for s in ("main", "p", "q", "temp", "nope"):
        for x in (a, "only1", "only2", "only3") if "index_info" not in f and "index_xinfo" not in f else (a, "i_only1", "i_only2", "i_only3"):
            print(f"=== pragmafn:{f} | function | {s}, {x}"); print("\n".join(base + [f"SELECT * FROM pragma_{f}('{x}', '{s}')", f"SELECT * FROM pragma_{f}('{x}') WHERE schema = '{s}'", f"SELECT p.* FROM (SELECT '{x}' AS n, '{s}' AS s) k, pragma_{f}(k.n, k.s) p", f"SELECT * FROM pragma_{f}('{x}' || '', '{s}')", f"SELECT * FROM pragma_{f}(lower('{x}'), '{s}')"]))
            print(f"=== pragmafn:{f} | statement | {s}, {x}"); print("\n".join(base + [f"PRAGMA {s}.{f}({x})"]))
    print(f"=== pragmafn:{f} | function | none, {a}"); print("\n".join(base + [f"SELECT * FROM pragma_{f}('{a}')"]))
for f in none:
    for s in ("main", "p", "q"):
        print(f"=== pragmafn:{f} | no argument, function | {s}"); print("\n".join(base + [f"SELECT * FROM pragma_{f} WHERE schema = '{s}'", f"SELECT * FROM pragma_{f}(NULL, '{s}')", f"SELECT * FROM pragma_{f}('{s}')"]))
        print(f"=== pragmafn:{f} | no argument, statement | {s}"); print("\n".join(base + [f"PRAGMA {s}.{f}"]))
