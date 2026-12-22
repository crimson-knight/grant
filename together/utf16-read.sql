PRAGMA encoding
SELECT 'search', count(*) FROM t WHERE a = 'Zoe'
SELECT 'no index', count(*) FROM t NOT INDEXED WHERE a = 'Zoe'
SELECT 'join', count(*) FROM q CROSS JOIN t ON t.a = q.a
SELECT 'exists', count(*) FROM q WHERE EXISTS (SELECT 1 FROM t WHERE t.a = q.a)
SELECT 'in', count(*) FROM t WHERE a IN ('Zoe', 'x')
SELECT 'wr', count(*) FROM wr WHERE a = 'Zoe'
SELECT 'range', count(*) FROM t WHERE a >= 'B'
