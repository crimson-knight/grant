"""The narrowed round: the three fixes and their edges."""
P=["%s> PRAGMA journal_mode=%s","%s> CREATE TABLE par(id INTEGER PRIMARY KEY, n UNIQUE)","%s> CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES par(id))","%s> CREATE TABLE d(id INTEGER PRIMARY KEY, x REFERENCES par(id))","%s> CREATE INDEX ci ON c(x)","%s> INSERT INTO par VALUES (1,'one')","%s> INSERT INTO c VALUES (1,1),(2,9)","%s> INSERT INTO d VALUES (1,8)"]
def f(k,jm): return [p%((k,jm) if p.count('%s')==2 else k) for p in P]
A=["'c'||''","lower('C')","q.n","?","'c'","'c'||'','p'","'c'||'','q'","q.n,'q'"]
n=0
def out(name,l):
    print("=== "+name); print('\n'.join(l))
for jm in ['wal','delete']:
  for a in A:
    if a=='?': continue
    sel=("SELECT f.* FROM (SELECT 'c' AS n) q, pragma_foreign_key_check(%s) f" if 'q.n' in a else "SELECT f.* FROM pragma_foreign_key_check(%s) f")%a
    two=f('o>',jm)[0:0]
    base=f('o',jm)+[l.replace('o>','o>q') for l in f('o',jm)]+["ATTACH 'DIR/p.db' AS p","ATTACH 'DIR/q.db' AS q"]
    for ev,chg in {'dropped from the first file':["o> DROP TABLE c"],'dropped from both':["o> DROP TABLE c","o>q DROP TABLE c"],'made again':["o> DROP TABLE c","o> CREATE TABLE c(id INTEGER PRIMARY KEY, x REFERENCES par(n))","o> INSERT INTO c VALUES (5,'none')"],'index added':["o> CREATE INDEX late ON c(x)"],'rows only':["o> INSERT INTO c VALUES (7,7)"]}.items():
      for how in ['run','prepared','tx','tx-late']:
        l=base+[sel]+(["p 1 "+sel] if how=='prepared' else [])+(["BEGIN"] if how=='tx' else [])+(["BEGIN","SELECT count(*) FROM p.par"] if how=='tx-late' else [])+chg+(["n 1","n 1"] if how=='prepared' else [sel,sel])+(["o> INSERT INTO par VALUES (77,'w')","COMMIT","o> INSERT INTO par VALUES (78,'w')"] if 'tx' in how else [])+["DETACH p","PRAGMA q.integrity_check"]
        out(f"fkc {a} {ev} {how} [{jm}]",l)
  for q in ["SELECT * FROM pragma_optimize('1')","SELECT * FROM pragma_optimize('-1')","SELECT * FROM pragma_optimize(1)","SELECT * FROM pragma_optimize('0x10002')","PRAGMA optimize","PRAGMA main.optimize","PRAGMA p.optimize","PRAGMA q.optimize","PRAGMA optimize(1)","PRAGMA optimize(-1)","PRAGMA optimize(0x10002)","ANALYZE","ANALYZE p"]:
    for stat in [0,1]:
      base=f('o',jm)+[l.replace('o>','o>q') for l in f('o',jm)]+(["o> ANALYZE","o>q ANALYZE"] if stat else [])+["CREATE TABLE z(a, b)","CREATE INDEX zi ON z(a)","INSERT INTO z VALUES (1,2)","ATTACH 'DIR/p.db' AS p","ATTACH 'DIR/q.db' AS q"]
      for how,l in {'run':[q,q],'after a query':["SELECT * FROM p.c WHERE x=1",q,"o> INSERT INTO c SELECT id+10, 1 FROM c",q],'locked':["o> BEGIN EXCLUSIVE",q,"o> COMMIT",q],'locked by a writer':["o> BEGIN IMMEDIATE",q,"o> COMMIT",q],'tx':["BEGIN",q,"o> INSERT INTO par VALUES (50,'w')","COMMIT",q],'prepared':["p 1 "+q,"o> CREATE INDEX late ON c(x)","n 1"]}.items():
        out(f"{q} {how} [{jm}{' stat' if stat else ''}]",base+l+["SELECT * FROM p.sqlite_stat1 ORDER BY 1,2","PRAGMA p.integrity_check"])
