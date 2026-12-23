# gen_twice.py : a statement prepared once and run twice while what its bare name means changes; "looks" is what the connection does with main in between
import sys,re
SQL={"SELECT":"SELECT * FROM X","INSERT":"INSERT INTO X(c) VALUES ('new')","UPDATE":"UPDATE X SET c = c || 'u'","DELETE":"DELETE FROM X WHERE a = (SELECT min(a) FROM X)",
"ADD COLUMN":"ALTER TABLE X ADD COLUMN z","RENAME COLUMN":"ALTER TABLE X RENAME COLUMN c TO z","DROP COLUMN":"ALTER TABLE X DROP COLUMN c","RENAME TO":"ALTER TABLE X RENAME TO other",
"DROP TABLE":"DROP TABLE X","DROP TABLE IF EXISTS":"DROP TABLE IF EXISTS X","CREATE INDEX in p":"CREATE INDEX p.made ON item(c)","CREATE INDEX IF NOT EXISTS":"CREATE INDEX IF NOT EXISTS p.made ON item(c)","CREATE INDEX":"CREATE INDEX made ON item(c)"}
T="(a INTEGER PRIMARY KEY, c, d)"
CHANGE={"nothing":[],"main gets a table":["o>m CREATE TABLE item"+T,"o>m INSERT INTO item VALUES (1,'m1',1),(2,'m2',2),(9,'m9',9)"],
"main gets a view":["o>m CREATE VIEW item AS SELECT n AS a, d AS c, d AS d FROM log"],"TEMP gets a table":["CREATE TEMP TABLE item"+T,"INSERT INTO temp.item VALUES (1,'t1',1),(2,'t2',2),(8,'t9',8)"],
"this connection makes main's table":["CREATE TABLE main.item"+T,"INSERT INTO main.item VALUES (1,'m1',1),(2,'m2',2),(9,'m9',9)"],
"p loses the table":["o> DROP TABLE item"],"p loses it, main gets one":["o> DROP TABLE item","o>m CREATE TABLE item"+T,"o>m INSERT INTO item VALUES (1,'m1',1),(2,'m2',2),(9,'m9',9)"],
"this connection drops p's table":["DROP TABLE p.item"]}
LOOK={"nothing":[],"SELECT on main":["SELECT count(*) FROM main.log"],"write to main":["INSERT INTO main.log VALUES (7, 7)"],"CREATE in main":["CREATE TABLE main.mine(a)"],
"SELECT on the bare name":["SELECT count(*), max(a) FROM item"],"SELECT on p":["SELECT count(*) FROM p.log"],"a missing name":["SELECT * FROM nobody"]}
SET=["o>m CREATE TABLE log(n, d)","o>m INSERT INTO log VALUES (1,1),(2,2)","o> CREATE TABLE item"+T,"o> INSERT INTO item VALUES (1,'p1',1),(2,'p2',2),(3,'p3',3)","o> CREATE TABLE log(n, d)","ATTACH 'DIR/p.db' AS p"]
SEE=[f"o>{f} SELECT type, name, sql FROM sqlite_schema ORDER BY name" for f in("m","")]+[f"o>{f} SELECT * FROM {t}" for f in("m","") for t in("item","other")]
out=sys.stdout.write
for mode in("wal","delete"):
  wal=["o>m PRAGMA journal_mode = wal","o> PRAGMA journal_mode = wal"] if mode=="wal" else []
  for kind,sql in SQL.items():
    for name in("item","p.item"):
      if name=="p.item" and "INDEX" in kind: continue
      for ch,change in CHANGE.items():
        for when in("before the first run","between the runs"):
          if ch=="nothing" and when!="between the runs": continue
          for lk,look in LOOK.items():
            for tx in("alone","tx","tx, ROLLBACK between","tx, ROLLBACK TO between","tx, then alone"):
              q=["p 1 "+(sql if "INDEX" in sql else re.sub(r"\bX\b",name,sql))]
              b={"alone":[],"tx, ROLLBACK TO between":["BEGIN","SAVEPOINT s"]}.get(tx,["BEGIN"]); m={"tx, ROLLBACK between":["ROLLBACK"],"tx, ROLLBACK TO between":["ROLLBACK TO s"],"tx, then alone":["COMMIT"]}.get(tx,[]); e=["COMMIT"] if tx in("tx","tx, ROLLBACK TO between") else []
              first=q+b+(change+["n 1"] if when.startswith("before") else ["n 1"])
              second=m+([] if when.startswith("before") else change)+look+["n 1"]
              out(f"=== twice: {kind}, {name} | {tx} | {ch}, {when}, then {lk} [{mode}]\n"+"\n".join(wal+SET+first+(SEE if not b else [])+second+(SEE if not e else [])+["n 1"]+e+SEE)+"\n")
