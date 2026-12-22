PRAGMA foreign_keys = ON
CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, d REAL REFERENCES t(a))
INSERT INTO t VALUES (2, '5', 5), (3, '5.0', 'x')
SELECT id, a, d FROM t ORDER BY id
PRAGMA foreign_key_check
