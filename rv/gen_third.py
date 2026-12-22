"""Ordinary statements on main while an analyzed file is attached in WAL mode and nothing of it was read yet."""
P=["o> PRAGMA journal_mode=wal","o> CREATE TABLE t(a, b)","o> CREATE INDEX i ON t(a, b)","o> CREATE TABLE u(a INTEGER PRIMARY KEY, b)","o> WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<500) INSERT INTO t SELECT n%7, n FROM r","o> INSERT INTO u VALUES (1,'u1')","o> ANALYZE"]
M=["CREATE TABLE z(a, b)","CREATE INDEX zi ON z(a, b)","CREATE INDEX zb ON z(b)","CREATE TABLE y(a UNIQUE, c)","WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<200) INSERT INTO z SELECT n%9, n FROM r","INSERT INTO y VALUES (1,2),(3,4)"]
Q=["SELECT count(*) FROM z","SELECT * FROM z WHERE a=3 LIMIT 3","SELECT count(*) FROM z WHERE a=3 AND b>50","SELECT b FROM z WHERE b BETWEEN 5 AND 9","SELECT a, count(*) FROM z GROUP BY a","SELECT * FROM z ORDER BY a, b LIMIT 4","SELECT * FROM z JOIN y ON y.a=z.a ORDER BY z.b LIMIT 4","SELECT * FROM y WHERE a IN (SELECT a FROM z WHERE b<30)","SELECT max(b) FROM z WHERE a=2","SELECT DISTINCT a FROM z","SELECT * FROM z WHERE a=1 OR b=2 ORDER BY b","EXPLAIN QUERY PLAN SELECT * FROM z WHERE a=3","UPDATE z SET b=b+1 WHERE a=3","DELETE FROM z WHERE a=4","INSERT INTO y VALUES (9,9)","SELECT count(*) FROM p.t WHERE a=3 AND b>50","SELECT * FROM p.u WHERE a=1","SELECT count(*) FROM p.t JOIN z ON z.a=t.a WHERE t.a=2","ANALYZE main.z","ANALYZE","PRAGMA optimize","PRAGMA main.optimize","PRAGMA p.optimize"]
for mine in ['', 'ANALYZE main']:
  for mw in [0,1]:
    for how in ['run','prepared','twice','tx']:
      for q in Q:
        l=P+["o!"]+(["PRAGMA journal_mode=WAL"] if mw else [])+M+([mine] if mine else [])+["ATTACH 'DIR/p.db' AS p"]
        l+={'run':[q],'prepared':["p 1 "+q,"o> INSERT INTO t VALUES (3,3)","o> ANALYZE","n 1","n 1"],'twice':[q,"o> INSERT INTO t VALUES (3,3)","o> ANALYZE",q],'tx':["BEGIN",q,q,"COMMIT"]}[how]
        print(f"=== {how} {q} [{'main analyzed ' if mine else ''}{'main wal' if mw else ''}]"); print('\n'.join(l+["SELECT count(*) FROM z"]))
