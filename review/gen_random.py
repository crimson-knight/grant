import random,sys
kind,seed,n=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]);R=random.Random(seed);c=R.choice;o=[]
IC=["PRAGMA integrity_check","PRAGMA quick_check"]
def q(s):return s.replace("'","''")
ASC=["'a'","'A'","'b'","'B '","'b'","''","'5'","'1e2'","' 7'","'x9'"]
def val(txt):
  r=R.random()
  if r<.15:return"NULL"
  if r<.5:return str(R.randint(-2,9))
  if r<.6:return c(["1.5","2.0","-0.0","1e20","9007199254740993","-9223372036854775808"])
  if r<.93:return c(txt)
  return c(["x''","x'00'","x'61'"])
def cols():
  l=[]
  for n_ in"abcd"[:R.randint(2,4)]:l.append([n_,c(["","","INT","TEXT","REAL","NUMERIC","BLOB","TEXT COLLATE NOCASE","COLLATE RTRIM"]),[]])
  return l
def cons(l,strict=False):
  # the second schema's constraints
  for x in l:
    if R.random()<.25:x[2].append("NOT NULL")
    if R.random()<.25:x[2].append("CHECK(%s)"%c(["%s>0","%s<>3","typeof(%s)<>'blob'","length(%s)<3","abs(%s)<8","%s LIKE '%%'","%s IS NOT NULL","%s=%s COLLATE NOCASE"]).replace("%s",x[0]).replace("%%","%"))
def term(l):
  x=c(l)[0];r=R.random()
  if r<.6:return x+c([""," DESC"," COLLATE NOCASE"," COLLATE RTRIM DESC",""])
  return c(["%s+1","lower(%s)","%s||'x'","length(%s)","abs(%s)","typeof(%s) DESC"])%x
def table(l,kind,extra=""):
  key={"r":"id INTEGER PRIMARY KEY","w":"id PRIMARY KEY","n":"id"}[kind]
  return"CREATE TABLE t(%s,%s%s)%s"%(key,",".join(" ".join([x[0],x[1]]+x[2]) for x in l),extra," WITHOUT ROWID"if kind=="w"else"")
def index(l,i,uniq):
  t=",".join(term(l) for _ in range(R.randint(1,2)));w=c(["","","",""," WHERE %s>1"%c(l)[0]," WHERE %s IS NOT NULL"%c(l)[0]])
  return"CREATE %%sINDEX i%d ON t(%s)%s"%(i,t,w)
def rw(n,s):return["UPDATE sqlite_schema SET sql='%s' WHERE name='%s'"%(q(s),n)]
U16=["'a'","'z'","'Zoe'","'Ł'","'Ā'","'ā'","'ÿ'","'þ'","'б в'","'бв'","'б'","'"+chr(0x1F600)+"'","'"+chr(0xFF21)+"'","'"+chr(0xE000)+"'","'A'","'aĀ'","'a '","'aa'"]
for s in range(n):
  o.append("=== %s%d"%(kind,seed*1000000+s))
  if kind in("damaged","sound"):
    enc=R.random()<.15;txt=U16 if enc else ASC
    if enc:o.append("PRAGMA encoding='%s'"%c(["UTF-16le","UTF-16be"]))
    l=cols();k=c("rrwn");o.append(table(l,k))
    if kind=="sound":
      cons(l);o[-1]=table(l,k)
    ix=[index(l,i,0) for i in range(R.randint(0,3))]
    for x in ix:o.append(x%(c(["","UNIQUE "]) if kind=="sound" else""))
    for i in range(R.randint(0,9)):o.append("INSERT OR IGNORE INTO t VALUES(%s,%s)"%(i*2+1,",".join(val(txt) for _ in l)))
    if kind=="damaged":
      o.append("PRAGMA writable_schema=ON")
      if R.random()<.7:
        cons(l)
        if R.random()<.4:
          for x in l:
            if R.random()<.5:x[1]=c(["","INT","TEXT","REAL","NUMERIC"])
        g=c(["",",g AS(%s||'')"%l[0][0],",g NOT NULL AS(%s)"%l[1][0],",CHECK(%s IS NOT %s)"%(l[0][0],l[1][0])]);o+=rw("t",table(l,k,g))
      for i,x in enumerate(ix):
        r=R.random()
        if r<.5:o+=rw("i%d"%i,x%"UNIQUE ")
        elif r<.7:o+=rw("i%d"%i,index(l,i,0)%c(["","UNIQUE "]))
    o.append("@test")
    if kind=="sound":
      for _ in range(R.randint(0,6)):
        o.append(c(["INSERT OR %s INTO t VALUES(%d,%s)"%(c(["IGNORE","REPLACE"]),R.randint(1,20),",".join(val(txt) for _ in l)),"UPDATE OR %s t SET %s=%s WHERE id=%d"%(c(["IGNORE","REPLACE"]),c(l)[0],val(txt),R.randint(1,20)),"DELETE FROM t WHERE id=%d"%R.randint(1,20)]+(["PRAGMA ignore_check_constraints=%d"%R.randint(0,1)]*2)))
    o+=IC
  else: # utf16 / utf16r : keys without (with) ranges; utf8 control
    e="UTF-8" if kind.endswith("8") else c(["UTF-16le","UTF-16be"]);txt=U16;K8=kind;kind=kind.rstrip("8")
    o+=["PRAGMA encoding='%s'"%e,"CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT%s,b TEXT)"%c([""," UNIQUE"," COLLATE NOCASE"]),"CREATE INDEX i ON t(%s)"%c(["a","a DESC","b","b,a","a,b"]),"CREATE TABLE w(k TEXT,v TEXT,PRIMARY KEY(%s)) WITHOUT ROWID"%c(["k","k DESC","k,v"]),"CREATE TABLE p(k TEXT,n INTEGER PRIMARY KEY)"]
    for i in range(R.randint(3,30)):o.append("INSERT OR IGNORE INTO t VALUES(%d,%s,%s)"%(i,c(txt),c(txt)));o.append("INSERT OR IGNORE INTO w VALUES(%s,%s)"%(c(txt),c(txt)))
    for i in range(R.randint(1,8)):o.append("INSERT INTO p VALUES(%s,%d)"%(c(txt),i))
    o.append("@test")
    for _ in range(8):
      v,w=c(txt),c(txt)
      if kind=="utf16":o.append(c(["SELECT id FROM t WHERE a=%s"%v,"SELECT id FROM t WHERE b=%s AND a=%s"%(v,w),"SELECT v FROM w WHERE k=%s"%v,"INSERT OR %s INTO t VALUES(%d,%s,%s)"%(c(["IGNORE","REPLACE","ABORT"]),R.randint(0,40),v,w),"INSERT OR REPLACE INTO w VALUES(%s,%s)"%(v,w),"UPDATE OR IGNORE t SET a=%s WHERE a=%s"%(v,w),"UPDATE OR REPLACE w SET k=%s WHERE k=%s"%(v,w),"DELETE FROM t WHERE a=%s"%v,"DELETE FROM w WHERE k=%s"%v,"INSERT INTO w VALUES(%s,'q') ON CONFLICT DO UPDATE SET v=v||'1'"%v]))
      elif kind=="utf16j":o.append(c(["SELECT p.n,t.id FROM p CROSS JOIN t ON t.a=p.k","SELECT p.n,t.id FROM p CROSS JOIN t ON t.b=p.k","SELECT p.n,w.v FROM p CROSS JOIN w ON w.k=p.k","SELECT id FROM t WHERE a IN (%s,%s)"%(v,w),"SELECT id FROM t WHERE a IN (SELECT k FROM p)","SELECT v FROM w WHERE k IN (SELECT k FROM p)","SELECT n,(SELECT count(*) FROM t WHERE a=p.k) FROM p","DELETE FROM t WHERE a IN (SELECT k FROM p WHERE n<3)","UPDATE t SET b=%s WHERE a IN (%s,%s)"%(v,v,w),"SELECT n FROM p WHERE EXISTS(SELECT 1 FROM t WHERE t.a=p.k)"]))
      elif kind=="utf16o":
        x=c(["a","b","a COLLATE NOCASE","b COLLATE RTRIM","lower(a)","a||b"]);y=c(["a","b"]);op=c(["<","<=",">",">="])
        o.append(c(["SELECT id,a FROM t NOT INDEXED ORDER BY %s,id"%x,"SELECT id FROM t ORDER BY %s DESC,id"%x,"SELECT min(%s),max(%s) FROM t"%(x,y),"SELECT id,min(a,b),max(a,b,%s) FROM t ORDER BY id"%v,"SELECT id FROM t WHERE a%sb ORDER BY id"%op,"SELECT %s,count(*),min(%s) FROM t GROUP BY 1"%(y,x),"SELECT DISTINCT %s FROM t ORDER BY 1"%y,"SELECT a FROM t UNION SELECT k FROM p","SELECT a FROM t EXCEPT SELECT k FROM w","SELECT a FROM t INTERSECT SELECT v FROM w","SELECT a FROM t UNION ALL SELECT k FROM w ORDER BY 1","SELECT id FROM t WHERE (a,b)%s(%s,%s) ORDER BY id"%(op,v,w),"SELECT id,row_number() OVER (ORDER BY a,id),max(b) OVER (PARTITION BY a ORDER BY b,id) FROM t ORDER BY id","SELECT id,rank() OVER (ORDER BY b),first_value(a) OVER (ORDER BY a DESC,id) FROM t ORDER BY id","SELECT group_concat(a,',' ORDER BY a,id) FROM t","SELECT group_concat(DISTINCT b) FROM (SELECT b FROM t ORDER BY b)","SELECT id FROM t WHERE CASE WHEN a%s%s THEN 1 ELSE 0 END ORDER BY id"%(op,v),"SELECT id FROM t WHERE a NOT BETWEEN %s AND %s ORDER BY id"%(v,w),"SELECT k,v FROM w ORDER BY k,v","SELECT k,v FROM w WHERE k%s%s ORDER BY k DESC,v"%(op,v),"SELECT n,(SELECT max(a) FROM t WHERE a%sp.k) FROM p ORDER BY n"%op,"SELECT id FROM t ORDER BY a,id LIMIT 3","SELECT a FROM t WHERE b=%s ORDER BY a LIMIT 1"%v,"CREATE TEMP TABLE IF NOT EXISTS tt AS SELECT a,b FROM t ORDER BY a","SELECT p.n,t.id FROM p JOIN t ON t.a%sp.k ORDER BY 1,2"%op,"UPDATE t SET b=(SELECT min(k) FROM w WHERE k%s%s)"%(op,v),"DELETE FROM t WHERE id IN (SELECT id FROM t ORDER BY a,id LIMIT 2)","CREATE INDEX IF NOT EXISTS px ON t(a) WHERE b%s%s"%(op,v),"WITH RECURSIVE r(x) AS (SELECT min(a) FROM t UNION SELECT (SELECT min(a) FROM t WHERE a>x) FROM r WHERE x IS NOT NULL) SELECT x FROM r","SELECT a FROM t WHERE a LIKE 'a%'","SELECT a FROM t WHERE a GLOB 'a*'","SELECT max(a),b FROM t","SELECT a,id FROM t GROUP BY a HAVING max(b)%s%s"%(op,v)]))
      else:o.append(c(["SELECT id FROM t WHERE a>=%s"%v,"SELECT id FROM t WHERE a<%s"%v,"SELECT id FROM t WHERE a BETWEEN %s AND %s"%(v,w),"SELECT id FROM t WHERE b=%s AND a>%s"%(v,w),"SELECT v FROM w WHERE k>%s"%v,"DELETE FROM t WHERE a>%s AND a<%s"%(v,w),"UPDATE t SET b=%s WHERE a<=%s"%(v,w),"DELETE FROM w WHERE k<%s"%v]))
    o+=IC;kind=K8
print("\n".join(o))
