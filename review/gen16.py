# Text in UTF-16 files through every object: gen16.py SEED FILES [ENC]
import random,sys
R=random.Random(int(sys.argv[1]));c=R.choice;o=[]
T=["a","z","A","Zoe","\u0141","\u0100","\u0101","\u00ff","\u00fe","\u0431 \u0432","\u0431\u0432","\u0431","\U0001f600","\U0001f601","\uff21","\ue000","\ufffd","\U0010ffff","\U00010000","a\u0100","a ","aa","","\u4e2d","\u4e2d\u6587","1","1.5","\u20ac","\u0131","\u0130"]
v=lambda:"NULL" if R.random()<.08 else str(R.randint(0,5)) if R.random()<.06 else "'%s'"%c(T)
op=lambda:c(["<","<=",">",">=","=","<>"])
for s in range(int(sys.argv[2])):
  e=sys.argv[3] if len(sys.argv)>3 else c(["UTF-16le","UTF-16be"]);wal=c(["","PRAGMA journal_mode=WAL"]);aux=R.random()<.55
  def schema():
    k=c(["","","DESC"]);co=c(["","","","COLLATE NOCASE","COLLATE RTRIM"])
    l=["PRAGMA encoding='%s'"%e,"CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT %s,b,g TEXT AS (a||'x') %s)"%(co,c(["","STORED"])),"CREATE INDEX i ON t(%s)"%c(["a","a DESC","b,a","g","a||b","a,b DESC","lower(a)"]),
     "CREATE %s INDEX j ON t(a) WHERE a%s%s"%(c(["","UNIQUE"]),op(),"'%s'"%c(T)),
     "CREATE TABLE w(k TEXT %s,s TEXT,v,PRIMARY KEY(%s)) WITHOUT ROWID"%(co,c(["k","k DESC","k,s","s,k DESC"])),
     "CREATE TABLE p(k TEXT PRIMARY KEY %s,n)"%co,"CREATE TABLE f(x TEXT REFERENCES p(k) ON DELETE %s ON UPDATE CASCADE,n)"%c(["CASCADE","SET NULL","NO ACTION"]),
     "CREATE VIEW q AS SELECT a,b,id FROM t WHERE a%s'%s'"%(op(),c(T)),"CREATE VIEW q2 AS SELECT k,count(*) n,min(s) lo,max(s) hi FROM w GROUP BY k","CREATE VIEW \"\u0141\" AS SELECT k AS \"\u0101\" FROM p",
     "CREATE TABLE log(n INTEGER PRIMARY KEY,m TEXT)"]
    if R.random()<.6:l.append("CREATE TRIGGER r AFTER %s ON t WHEN new.a%s'%s' BEGIN INSERT INTO log(m) VALUES('\u0141'||new.a); UPDATE w SET v=(SELECT max(a) FROM t WHERE a<new.a) WHERE k%snew.a; END"%(c(["INSERT","UPDATE"]),op(),c(T),c([">=","<","="])))
    if R.random()<.3:l.append("CREATE TRIGGER r2 INSTEAD OF INSERT ON q BEGIN INSERT OR IGNORE INTO t(a,b) VALUES(new.a,new.b); END")
    if wal:l.append(wal)
    for i in range(0,R.randint(4,45)):l.append("INSERT OR IGNORE INTO t(id,a,b) VALUES(%d,%s,%s)"%(i,v(),v()));l.append("INSERT OR IGNORE INTO w VALUES('%s','%s',%s)"%(c(T),c(T),v()))
    for i in range(R.randint(1,9)):l.append("INSERT OR IGNORE INTO p VALUES('%s',%d)"%(c(T),i))
    for i in range(R.randint(0,6)):l.append("INSERT INTO f SELECT k,%d FROM p ORDER BY n LIMIT 1 OFFSET %d"%(i,i))
    if R.random()<.2:l.append("ANALYZE")
    return l
  o.append("=== u%d%s%s"%(s,"-wal" if wal else"","-aux" if aux else""));o+=schema()
  if aux:o.append("@aux");o+=schema()
  o.append("@test");o.append("PRAGMA foreign_keys=ON")
  D=["main."]+(["aux."]*2 if aux else [])
  new=False
  for _ in range(16):
    x=c(D);y=c(D);A,B,O=v(),v(),op()
    if new and R.random()<.5:x="new." if R.random()<.5 else x
    if x=="new.":
      o.append(c(["INSERT OR %s INTO new.t VALUES(%s,%s)"%(c(["IGNORE","REPLACE"]),A,B),"SELECT a FROM new.t WHERE a%s%s ORDER BY a"%(O,A),"SELECT n.a,t.id FROM new.t n JOIN main.t ON t.a=n.a ORDER BY 1,2","PRAGMA new.integrity_check","DELETE FROM new.t WHERE a%s%s"%(O,A),"INSERT OR IGNORE INTO new.t SELECT a,b FROM main.t ORDER BY a DESC,id","CREATE INDEX IF NOT EXISTS new.k ON t(b,a)","PRAGMA new.encoding"]));continue
    q=c(["SELECT id,a FROM {x}t WHERE a%s%s ORDER BY a,id"%(O,A),"SELECT id,g FROM {x}t WHERE g BETWEEN %s AND %s ORDER BY g,id"%(A,B),"SELECT * FROM {x}q ORDER BY a DESC,id","SELECT * FROM {x}q2 ORDER BY 1,2","SELECT * FROM {x}\"\u0141\" ORDER BY 1",
     "SELECT x.id,y.k,y.s FROM {x}t x JOIN {y}w y ON y.k=x.a ORDER BY 1,2,3","SELECT x.id,y.id FROM {x}t x JOIN {y}t y ON y.a%sx.b ORDER BY 1,2"%O,"SELECT x.id,y.k FROM {x}t x LEFT JOIN {y}p y ON y.k=x.a ORDER BY 1,2","SELECT k FROM {x}w UNION SELECT a FROM {y}t ORDER BY 1","SELECT k FROM {x}w EXCEPT SELECT a FROM {y}t","SELECT s FROM {x}w INTERSECT SELECT a FROM {y}t",
     "SELECT min(a),max(a),min(b),max(g),count(DISTINCT a) FROM {x}t","SELECT k,s FROM {x}w WHERE k%s%s AND s>%s ORDER BY k,s"%(O,A,B),"SELECT k,s FROM {x}w WHERE (k,s)>(%s,%s) ORDER BY 1,2"%(A,B),"SELECT id FROM {x}t WHERE a IN (SELECT k FROM {y}w WHERE k%s%s) ORDER BY id"%(O,A),"SELECT id FROM {x}t WHERE a||b%s%s ORDER BY id"%(O,A),"SELECT id FROM {x}t WHERE lower(a)%slower(%s) ORDER BY id"%(O,A),"SELECT id FROM {x}t WHERE a LIKE 'a%' ORDER BY id","SELECT id FROM {x}t WHERE a GLOB '\u0431*' ORDER BY id",
     "INSERT OR %s INTO {x}t(id,a,b) VALUES(%d,%s,%s)"%(c(["IGNORE","REPLACE","ABORT"]),R.randint(0,60),A,B),"INSERT INTO {x}w VALUES('%s','%s',%s) ON CONFLICT DO UPDATE SET v=excluded.v||'\u0101' WHERE k%s%s"%(c(T),c(T),B,O,A),"UPDATE OR IGNORE {x}t SET a=%s WHERE a%s%s"%(B,O,A),"UPDATE OR REPLACE {x}w SET k='%s' WHERE k%s%s"%(c(T),O,A),"UPDATE {x}t SET b=(SELECT min(k) FROM {y}w WHERE k%st.a)"%O,"DELETE FROM {x}t WHERE a%s%s"%(O,A),"DELETE FROM {x}w WHERE k%s%s"%(O,A),
     "DELETE FROM {x}p WHERE k%s%s"%(O,A),"UPDATE OR IGNORE {x}p SET k=%s WHERE k=(SELECT max(k) FROM {x}p)"%"'%s'"%c(T),"INSERT INTO {x}f VALUES(%s,1)"%A,"INSERT INTO {x}q(a,b) VALUES(%s,%s)"%(A,B),"INSERT OR IGNORE INTO {x}t(a,b) SELECT k,s FROM {y}w ORDER BY s,k","UPDATE OR IGNORE {x}t SET b=p.n FROM {x}p AS p WHERE p.k=t.a","INSERT INTO {x}log(m) VALUES(%s) RETURNING m"%A,"DELETE FROM {x}t WHERE id%%7=1 AND a%s%s RETURNING id,a"%(O,A),
     "CREATE TABLE IF NOT EXISTS {x}ct AS SELECT a,b FROM {y}t ORDER BY a,id","CREATE UNIQUE INDEX IF NOT EXISTS {x}ci ON w(s,k,v)","CREATE TEMP TABLE IF NOT EXISTS tt(a TEXT PRIMARY KEY,b) WITHOUT ROWID","INSERT OR IGNORE INTO temp.tt SELECT a,b FROM {x}t WHERE a IS NOT NULL ORDER BY id","SELECT a FROM temp.tt WHERE a%s%s ORDER BY a"%(O,A),"SELECT a,b FROM temp.tt JOIN {x}w ON k=a ORDER BY 1,2","ALTER TABLE {x}log ADD COLUMN \"\u0141%d\" TEXT DEFAULT '\u0100'"%R.randint(0,9),"ALTER TABLE {x}log RENAME COLUMN m TO \"\u0101m\"","ALTER TABLE {x}ct RENAME TO \"\U0001f600\"","SELECT name,sql FROM {x}sqlite_schema ORDER BY name","DROP INDEX IF EXISTS {x}i","DROP TABLE IF EXISTS {x}ct",
     "BEGIN","COMMIT","ROLLBACK","SAVEPOINT s","ROLLBACK TO s","RELEASE s","BEGIN IMMEDIATE","COMMIT","COMMIT","REINDEX","VACUUM","PRAGMA wal_checkpoint","PRAGMA foreign_key_check","PRAGMA integrity_check","PRAGMA quick_check","PRAGMA encoding","ANALYZE","SELECT unistr('\\\\0141')=%s"%A,"SELECT quote(%s),upper(%s),length(%s),unicode(%s),instr(%s,'\u0100'),substr(%s,1,1)"%((A,)*6),"SELECT group_concat(m,'|') FROM {x}log","SELECT quote(max(a,b)),quote(min(a,b,%s)) FROM {x}t ORDER BY id"%A,"SELECT DISTINCT b FROM {x}t ORDER BY b DESC","SELECT b,count(*) FROM {x}t GROUP BY b HAVING max(a)%s%s"%(O,A)])
    if not new and R.random()<.12:
      new=True;o+=["ATTACH '@NEW@' AS new","CREATE TABLE new.t(a TEXT PRIMARY KEY,b)","PRAGMA new.encoding"]
      if R.random()<.5:o+=["INSERT OR IGNORE INTO new.t SELECT a,b FROM main.t ORDER BY id","DETACH new","ATTACH '@NEW@' AS new","SELECT a FROM new.t ORDER BY a"]
    elif not new and R.random()<.05:o+=["VACUUM INTO '@NEW@'","ATTACH '@NEW@' AS new","SELECT a FROM new.t WHERE a>='b' ORDER BY a","DETACH new"];new=None
    o.append(q.replace("{x}",x if "temp" not in q or "FROM {x}" in q or "JOIN {x}" in q else x).replace("{y}",y))
  o+=["ROLLBACK","PRAGMA integrity_check"]
  if new is None:new=True
print("\n".join(o).encode("utf-8","surrogatepass").decode("utf-8","replace"))
