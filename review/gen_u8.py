# UTF-8 files: joins, EXISTS, IN and count subqueries on text keys. gen_u8.py SEED FILES
import random,sys
R=random.Random(int(sys.argv[1]));c=R.choice;o=[]
P=["","a","A","b","B","z","Z","ab","aB","é","É","e\u0301","ñ","ß","Ł","ł","Zoë","zoe","Ünal","б","бв","б в","中","中文","\uffff","\ufb01","\uff21","\U0001f600","\U0001f600a","\U00010348","a ","a  "," a","A ","1","01","1.0","1.5","-1","1e2","100","9223372036854775807","9007199254740993","0","é ","null","a\u00a0"]
N=["NULL","1","1.5","-1","100","0","1.0","9223372036854775807","x''","x'61'"]
def val(big):
  r=R.random()
  if r<.08:return"NULL"
  if r<.18:return c(N)
  if big and r<.75:return"'%s%d'"%(c(P),R.randint(0,400))
  return"'%s'"%c(P)
TY=["TEXT","VARCHAR(20)","VARCHAR","","","NVARCHAR(9)","TEXT NOT NULL DEFAULT ''"]
CO=["",""," COLLATE BINARY"," COLLATE NOCASE"," COLLATE RTRIM"]
def col(n):return"%s %s%s"%(n,c(TY),c(CO))
for s in range(int(sys.argv[2])):
  big=R.random()<.12;made=c("cg")
  o.append("=== %s%s%d"%(made,"B" if big else "s",s))
  if made=="g":o.append("--grant")
  o.append("CREATE TABLE t(%s,%s,%s%s)"%(c(["id INTEGER PRIMARY KEY","id INTEGER PRIMARY KEY","id INT"]),col("a"),col("b"),c([""," ,UNIQUE(a,b)",",UNIQUE(a)"])))
  o.append("CREATE INDEX i ON t(%s)"%c(["a"+c(CO)+c([""," DESC"]),"a,b","b"+c(CO),"b DESC,a","a"]))
  if R.random()<.5:o.append("CREATE INDEX j ON t(b)%s"%c([""," WHERE b IS NOT NULL"," WHERE b>'a'"]))
  o.append("CREATE TABLE w(%s,v,PRIMARY KEY(k%s)) WITHOUT ROWID"%(col("k"),c([""," DESC",""])))
  o.append("CREATE TABLE p(n INTEGER PRIMARY KEY,%s,%s)"%(col("k"),"m "+c(["TEXT","INTEGER","NUMERIC","REAL",""])))
  if R.random()<.3:o.append("CREATE INDEX pi ON p(k)")
  if R.random()<.3:o.append("CREATE VIEW q AS SELECT n,k FROM p ORDER BY k")
  nt=R.randint(250,700) if big else R.randint(0,30)
  for i in range(0,nt,50):o.append("INSERT OR IGNORE INTO t VALUES "+",".join("(%d,%s,%s)"%(i+j,val(big),val(big)) for j in range(min(50,nt-i))))
  for i in range(0,nt,50):o.append("INSERT OR IGNORE INTO w VALUES "+",".join("(%s,%d)"%(val(big),i+j) for j in range(min(50,nt-i))))
  o.append("INSERT OR IGNORE INTO p VALUES "+",".join("(%d,%s,%s)"%(i,val(big),val(big)) for i in range(R.randint(1,60 if big else 14))))
  if R.random()<.15:o.append("ANALYZE")
  o.append("@test")
  for _ in range(8):
    x=c(["a","a","b"]);y=c(["k","k","k","m"]);cc=c(["","","",""," COLLATE NOCASE"," COLLATE RTRIM"," COLLATE BINARY"]);op=c(["=","=","=","=="," IS "])
    d=c(["","NOT "]);src=c(["p","p","p","(SELECT * FROM p ORDER BY k)","(SELECT * FROM p ORDER BY k DESC)","(SELECT DISTINCT k,m,n FROM p ORDER BY m)"])
    L=",".join(val(big) for _ in range(R.randint(1,6)))
    o.append(c([
     "SELECT p.n,t.id FROM %s p CROSS JOIN t ON t.%s%sp.%s%s"%(src,x,op,y,cc),
     "SELECT p.n,t.id FROM %s p JOIN t ON p.%s%s%st.%s"%(src,y,cc,op,x),
     "SELECT p.n,t.id,t.%s FROM %s p LEFT JOIN t ON t.%s%sp.%s%s"%(x,src,x,op,y,cc),
     "SELECT p.n FROM p LEFT JOIN t ON t.%s=p.%s WHERE t.id IS NULL"%(x,y),
     "SELECT p.n,w.v FROM %s p CROSS JOIN w ON w.k%sp.%s%s"%(src,op,y,cc),
     "SELECT p.n,t.id FROM p CROSS JOIN t ON t.a=p.k AND t.b=p.m",
     "SELECT x.id,y.id FROM t x JOIN t y ON y.%s=x.%s WHERE x.id<60"%(x,c("ab")),
     "SELECT p.n,t.id,w.v FROM p JOIN t ON t.%s=p.%s JOIN w ON w.k=t.%s"%(x,y,c("ab")),
     "SELECT n FROM %s p WHERE %sEXISTS(SELECT 1 FROM t WHERE t.%s%sp.%s%s)"%(src,d,x,op,y,cc),
     "SELECT n FROM p WHERE %sEXISTS(SELECT 1 FROM w WHERE w.k=p.%s)"%(d,y),
     "SELECT id FROM t WHERE %s%s %sIN (%s)"%(x,cc,d,L),
     "SELECT v FROM w WHERE k %sIN (%s)"%(d,L),
     "SELECT id FROM t WHERE %s %sIN (SELECT %s FROM p)"%(x,d,y),
     "SELECT id FROM t WHERE %s IN (SELECT k FROM w WHERE v<%d)"%(x,R.randint(0,60)),
     "SELECT v FROM w WHERE k %sIN (SELECT %s FROM p)"%(d,y),
     "SELECT id FROM t WHERE (a,b) IN (SELECT k,m FROM p)",
     "SELECT n,(SELECT count(*) FROM t WHERE %s%sp.%s%s) FROM %s p"%(x,op,y,cc,src),
     "SELECT n,(SELECT count(*) FROM w WHERE k=p.%s) FROM p"%y,
     "SELECT p.%s,count(t.id),min(t.id) FROM p LEFT JOIN t ON t.%s=p.%s GROUP BY p.n"%(y,x,y),
     "SELECT id FROM t WHERE %s=%s"%(x,val(big)),
     "SELECT id FROM t WHERE %s%s=%s"%(x,cc,val(big))]))
print("\n".join(o))
