o=[]
def add(n,setup,test,aux=()):
  o.append("=== "+n);o.extend(setup)
  if aux:o.append("@aux");o.extend(aux)
  o.append("@test");o.extend(test)
IC=["PRAGMA integrity_check","PRAGMA quick_check"]
W="PRAGMA writable_schema=ON"
rw=lambda n,s:[W,"UPDATE sqlite_schema SET sql='%s' WHERE name='%s'"%(s.replace("'","''"),n)]
# pragma forms
bad=["CREATE TABLE t(id INTEGER PRIMARY KEY,a)","INSERT INTO t VALUES(1,NULL),(2,NULL),(3,3)","CREATE TABLE u(a)","INSERT INTO u VALUES(1)"]+rw("t","CREATE TABLE t(id INTEGER PRIMARY KEY,a NOT NULL)")
add("arg",bad,[p%f for f in("integrity_check","quick_check") for p in("PRAGMA %s(1)","PRAGMA %s=1","PRAGMA %s(0)","PRAGMA %s(-1)","PRAGMA %s(200)","PRAGMA %s(t)","PRAGMA %s(u)","PRAGMA %s('u')","PRAGMA %s(nosuch)","PRAGMA main.%s(u)")])
add("schema names",bad,["PRAGMA MAIN.integrity_check","PRAGMA Temp.quick_check","PRAGMA nosuch.integrity_check","PRAGMA AUX.integrity_check","PRAGMA \"aux\".quick_check","PRAGMA Aux.Integrity_Check","SELECT * FROM pragma_integrity_check","SELECT * FROM pragma_integrity_check('u')","SELECT * FROM pragma_integrity_check(1)","SELECT * FROM pragma_quick_check WHERE schema='aux'","SELECT * FROM pragma_integrity_check(NULL,'aux')"],["CREATE TABLE z(a)","INSERT INTO z VALUES(NULL)"]+rw("z","CREATE TABLE z(a NOT NULL)"))
add("empty",["PRAGMA user_version=1"],IC)
# CHECK functions
for f in """abs(a)>=0;length(a)>=0;a LIKE '%';a GLOB '*';lower(a) IS NOT 'q';json_valid(a) IN (0,1);json_type('[1]') = 'array';typeof(a)<>'zz';date(a) IS NOT '1';strftime('%Y',a) IS NOT 'q';unixepoch(a) IS NOT 7;soundex(a)<>'q';hex(a)<>'q';unhex('41')=x'41';printf('%d',a)<>'q';format('%d',a)<>'q';instr(a,'z')=0;substr(a,1,1)<>'z';round(a)>=0;coalesce(a,1)=a;ifnull(a,1)=a;iif(a,1,1)=1;if(a,1,1)=1;likely(a>0);unlikely(a>0);likelihood(a>0,0.5);quote(a)<>'z';char(65)='A';unicode('A')=65;zeroblob(2)=x'0000';octet_length(a)>0;sqrt(4)=2;pow(2,2)=4;ln(1)=0;concat(a,'x')<>'q';concat_ws(',',a,1)<>'q';string_agg(a,1)=1;random()<>0;julianday(a) IS NOT 1;timediff('2020-01-01','2019-01-01') IS NOT NULL;json_array_length('[1]')=1;a ->> '$' IS NOT 'z';jsonb('[1]') IS NOT NULL;json_error_position('[1]')=0;json_pretty('[1]')='[1]' OR 1;a IN (1,2,3);a BETWEEN 1 AND 3;CASE WHEN a THEN 1 ELSE 1 END;a COLLATE NOCASE=a;a REGEXP 'x';a MATCH 'x';sqlite_version()<>'q';changes()>=0;current_timestamp<>'q';max(a,1)>0;min(a,1)>0;nullif(a,9)=a;trim(a)<>'q';replace(a,'z','y')<>'q';sign(a)=1;subtype(a)=0;total_changes()>=0;last_insert_rowid()>=0;CAST(a AS TEXT)<>'q';a IS TRUE;"a">0;t.a>0;id>0;rowid>0;a>0 COLLATE NOSUCH;(a,1)=(a,1);(SELECT 1);?1;a>"zz";a<>'x' ESCAPE 'y';datetime('now')<>'q';date(a,'localtime') IS NOT 'q';unistr('a')='a';mod(4,2)=0;pi()>3;atan2(1,1)>0;json_group_array(a)=1;count(*)=1;load_extension(a)=1;sqlite_offset(a)=1;row_number() OVER ()=1;bm25(a)=1""".split(";"):
  for q in("1","'x'","NULL"):
    add("check fn %s %s"%(f,q),["CREATE TABLE t(id INTEGER PRIMARY KEY,a)","INSERT INTO t VALUES(1,%s)"%q]+rw("t","CREATE TABLE t(id INTEGER PRIMARY KEY,a,CHECK(%s))"%f),IC+["SELECT * FROM pragma_quick_check"])
# declared, valid checks that C accepts
# index expression that cannot compile / unknown collation
for n,i in(("fn","CREATE INDEX i ON t(nosuch(a))"),("coll","CREATE INDEX i ON t(a COLLATE nosuch)"),("where","CREATE INDEX i ON t(a) WHERE nosuch(a)"),("raise","CREATE INDEX i ON t(abs(a))")):
  add("index "+n,["CREATE TABLE t(id INTEGER PRIMARY KEY,a)","CREATE INDEX i ON t(a)","INSERT INTO t VALUES(1,-9223372036854775808),(2,2)"]+rw("i",i),IC)
add("table collation",["CREATE TABLE t(id INTEGER PRIMARY KEY,a)","INSERT INTO t VALUES(1,1)"]+rw("t","CREATE TABLE t(id INTEGER PRIMARY KEY,a COLLATE nosuch CHECK(a>0))"),IC)
# schema objects of every sort
add("objects",["CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT,a UNIQUE)","INSERT INTO t(a) VALUES(1),(2)","CREATE VIEW v AS SELECT nosuch FROM t","CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END","CREATE VIRTUAL TABLE f USING fts5(x)","CREATE TABLE \"a b.c\"(\"x y\" NOT NULL CHECK(\"x y\">0))","INSERT INTO \"a b.c\" VALUES(1)","ANALYZE","CREATE TABLE e AS SELECT 1 AS q, 'x' AS r"],IC)
add("names",["CREATE TABLE \"a b.c\"(\"x y\")","INSERT INTO \"a b.c\" VALUES(NULL)"]+rw("a b.c","CREATE TABLE \"a b.c\"(\"x y\" NOT NULL)"),IC)
# added columns, defaults, generated
A=["CREATE TABLE t(id INTEGER PRIMARY KEY,a)","INSERT INTO t VALUES(1,1),(2,2)"]
for c in("b NOT NULL DEFAULT 5","b TEXT DEFAULT 5","b INT DEFAULT 'x'","b INT DEFAULT '5'","b REAL DEFAULT 5 CHECK(b>4)","b CHECK(b>4)","b DEFAULT 5 CHECK(b<4)","b AS(a+1)","b NOT NULL AS(a)","b NOT NULL AS(nullif(a,2))","b INT AS(a||'')","b TEXT AS(a)","b AS(a) CHECK(b<2)","b REFERENCES t","b CHECK(a<2)","b CHECK(typeof(b)='null')"):
  T=["ALTER TABLE t ADD COLUMN "+c]+IC+["SELECT * FROM t"]
  add("add "+c,A,T); add("add ignore "+c,A,["PRAGMA ignore_check_constraints=ON"]+T+["PRAGMA ignore_check_constraints=OFF"]+IC)
  add("add rewritten "+c,A+rw("t","CREATE TABLE t(id INTEGER PRIMARY KEY,a,%s)"%c),IC)
  add("add strict "+c,["CREATE TABLE t(id INTEGER PRIMARY KEY,a INT) STRICT","INSERT INTO t VALUES(1,1),(2,2)"],T)
# ignore_check_constraints
T="CREATE TABLE t(id INTEGER PRIMARY KEY,a CHECK(a>0),b UNIQUE CHECK(b IS NOT 7) ON CONFLICT %s)"
for v in("ON","1","yes","true","'on'","2","-1","OFF","no","0","banana"):
  add("flag "+v,["CREATE TABLE t(a CHECK(a>0))"],["PRAGMA ignore_check_constraints="+v,"PRAGMA ignore_check_constraints","INSERT INTO t VALUES(-1)","PRAGMA main.ignore_check_constraints","PRAGMA ignore_check_constraints(0)","INSERT INTO t VALUES(-2)","SELECT * FROM t"]+IC)
for v in("INSERT","INSERT OR IGNORE","INSERT OR REPLACE","INSERT OR FAIL","INSERT OR ROLLBACK"):
  add("ignore writes "+v,["CREATE TABLE t(id INTEGER PRIMARY KEY,a CHECK(a>0),b UNIQUE,c NOT NULL DEFAULT 4)","CREATE TABLE s(x INT CHECK(x>0)) STRICT","CREATE TABLE l(z CHECK(z>0))","CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT INTO l VALUES(new.a); END","INSERT INTO t VALUES(1,1,1,1)"],
   ["BEGIN","PRAGMA ignore_check_constraints=ON",v+" INTO t VALUES(2,-2,2,2)",v+" INTO t VALUES(3,-3,1,2)",v+" INTO t VALUES(4,-3,8,NULL)",v+" INTO s VALUES('x')",v+" INTO s VALUES(-1)","SAVEPOINT s","INSERT INTO t VALUES(1,-1,1,1) ON CONFLICT(id) DO UPDATE SET a=-9","UPDATE t SET a=-a","ROLLBACK TO s","PRAGMA ignore_check_constraints","COMMIT","PRAGMA ignore_check_constraints=OFF",v+" INTO t VALUES(9,-2,9,2)","UPDATE t SET b=b+100","SELECT * FROM t","SELECT * FROM l","SELECT * FROM s"]+IC)
add("vacuum",["CREATE TABLE t(a CHECK(a>0),b)","PRAGMA ignore_check_constraints=ON","INSERT INTO t VALUES(-1,2)"],["VACUUM","SELECT * FROM t","REINDEX","CREATE INDEX i ON t(b)","ALTER TABLE t RENAME COLUMN b TO c","ALTER TABLE t DROP COLUMN c","ALTER TABLE t RENAME TO q"]+IC)
# temp, attached
add("temp faults",["CREATE TABLE m(a)"],["CREATE TEMP TABLE x(a CHECK(a>0),b UNIQUE)","PRAGMA ignore_check_constraints=1","INSERT INTO x VALUES(-1,1)","PRAGMA ignore_check_constraints=0"]+IC+["PRAGMA temp.integrity_check","PRAGMA main.integrity_check","BEGIN","INSERT INTO x VALUES(1,2)","INSERT INTO m VALUES(1)"]+IC+["ROLLBACK"]+IC)
add("many faults over tables",sum([["CREATE TABLE t%d(a)"%i,"WITH n(i) AS(VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<40) INSERT INTO t%d SELECT NULL FROM n"%i]+rw("t%d"%i,"CREATE TABLE t%d(a NOT NULL)"%i) for i in range(3)],[]),IC)
# storage: REAL as integers, big ints, NaN etc
for ty in("REAL","NUMERIC","INT","TEXT","BLOB","","ANY","DATE","BOOLEAN","CHAR(3)","FLOATING POINT","DOUBLE","CLOB","none"):
  add("types "+ty,["CREATE TABLE t(id INTEGER PRIMARY KEY,a,b)","CREATE INDEX i ON t(a)","INSERT INTO t(a) VALUES(1),(1.5),(1e300),('1'),(' 1'),('1 '),('1x'),('0x10'),('1e5'),(''),(x'31'),(NULL),(9223372036854775807),('9223372036854775808'),(9007199254740993),('-'),('+1'),('.5'),('1.'),('inf'),('nan'),(9e999),('1_000')"]+rw("t","CREATE TABLE t(id INTEGER PRIMARY KEY,a %s,b)"%ty),IC)
# unique keys: same across types, NOT NULL PK of without rowid, partial, rowid in idx
for ix in("a,id","id","a,b COLLATE NOCASE","a COLLATE RTRIM","b DESC,a","a) WHERE b IS NOT NULL --","lower(b)","a+0,b","id,a"):
  c=ix+")" if "--" not in ix else ix.replace(" --","")
  for sfx,pk in(("","id INTEGER PRIMARY KEY"),(" WITHOUT ROWID","id PRIMARY KEY"),("","id INT PRIMARY KEY")):
    add("unique %s %s%s"%(ix,pk,sfx),["CREATE TABLE t(%s,a,b)%s"%(pk,sfx),"CREATE INDEX i ON t("+c,"INSERT INTO t VALUES(1,1,'x'),(2,1.0,'X'),(3,'a ','x '),(4,'a','x'),(5,NULL,'q'),(6,NULL,'q'),(7,1,'x'),(8,x'00',NULL),(9,x'00',NULL)"]+rw("i","CREATE UNIQUE INDEX i ON t("+c),IC)
# lone surrogates / odd bytes / invalid text
for enc in("UTF-8","UTF-16le","UTF-16be"):
  bl=("x'00D8'","x'00DC'","x'D800'","x'E000'","x'FFFD'","x'FDFF'","x'0041'","x'4100'","x'41'","x'414243'","x'0000'","x''","x'FF'","x'C3'")
  sound=["PRAGMA encoding='%s'"%enc,"CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT)","CREATE INDEX i ON t(a)","INSERT INTO t(a) VALUES"+",".join("(CAST(%s AS TEXT))"%x for x in bl)+",('A'),('Z'),('')"]
  add("odd text "+enc,sound,IC+["SELECT id FROM t WHERE a='Z'","SELECT id FROM t WHERE a='A'","SELECT x.id,y.id FROM t x JOIN t y ON y.a=x.a","UPDATE t SET a='B' WHERE a='Z'"]+IC)
  for x in bl: add("one odd text %s %s"%(enc,x),["PRAGMA encoding='%s'"%enc,"CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT)","CREATE INDEX i ON t(a)","INSERT INTO t(a) VALUES('A'),(CAST(%s AS TEXT)),('Z'),(char(0xE000)),(char(0xFFFF)),(char(0x10000))"%x],IC+["SELECT id FROM t WHERE a='Z'","SELECT id FROM t WHERE a=char(0xE000)","SELECT id FROM t WHERE a=char(0xFFFF)","SELECT id FROM t WHERE a=char(0x10000)"])
# issue 469's shape and joins
for enc,ks in(("UTF-16le",("Adam","Łukasz","Zoe","ā","z","Ā","б в","бв")),("UTF-16be",("a","\U0001F600","\uFF21","\U0010FFFF","\uE000","z"))):
  v=",".join("(%d,'%s')"%(i,k) for i,k in enumerate(ks,1))
  S=["PRAGMA encoding='%s'"%enc,"CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT)","CREATE INDEX i ON t(a)","INSERT INTO t VALUES"+v,"CREATE TABLE p(k TEXT,n)","INSERT INTO p SELECT a,id FROM t ORDER BY id","CREATE TABLE w(k TEXT PRIMARY KEY,n) WITHOUT ROWID","INSERT INTO w SELECT a,id FROM t","CREATE TABLE c(x TEXT REFERENCES w(k) ON DELETE CASCADE)","INSERT INTO c SELECT a FROM t","CREATE INDEX ci ON c(x)"]
  K=",".join("'%s'"%k for k in ks)
  add("joins "+enc,S,["SELECT p.n,t.id FROM p CROSS JOIN t ON t.a=p.k","SELECT p.n,w.n FROM p CROSS JOIN w ON w.k=p.k","SELECT p.n,(SELECT id FROM t WHERE a=p.k) FROM p","SELECT id FROM t WHERE a IN (%s)"%K,"SELECT id FROM t WHERE a IN (SELECT k FROM p)","SELECT n FROM w WHERE k IN (SELECT k FROM p)","SELECT p.n FROM p WHERE EXISTS(SELECT 1 FROM t WHERE a=p.k)","SELECT p.n FROM p LEFT JOIN t ON t.a=p.k WHERE t.id IS NULL","SELECT p.n FROM p WHERE k NOT IN (SELECT a FROM t)"]+IC)
  add("join update "+enc,S,["UPDATE t SET id=id+100 WHERE a IN (SELECT k FROM p)","SELECT * FROM t NOT INDEXED"])
  add("join update from "+enc,S,["UPDATE t SET id=id+100 FROM p WHERE t.a=p.k","SELECT * FROM t NOT INDEXED"])
  add("join delete "+enc,S,["DELETE FROM t WHERE a IN (%s)"%K,"SELECT * FROM t NOT INDEXED"])
  add("fk "+enc,S,["PRAGMA foreign_keys=ON","PRAGMA foreign_key_check","DELETE FROM w","SELECT * FROM c NOT INDEXED"])
E=("UTF-8","UTF-16le","UTF-16be")
for m in E:
  for x in E:
    for e in(0,1):
      M=["PRAGMA encoding='%s'"%m]+([] if e else ["CREATE TABLE m(a TEXT UNIQUE,b CHECK(b<'\u0100'))","INSERT INTO m VALUES('Zoe','a'),('\u0141','b')"])+["PRAGMA user_version=3"]
      add("enc %s %s empty%d"%(m,x,e),M,["PRAGMA encoding","PRAGMA aux.encoding","SELECT * FROM aux.z ORDER BY 1","INSERT INTO aux.z VALUES('\u0141'),('Zoe')","SELECT * FROM aux.z ORDER BY 1","ATTACH ':memory:' AS mm","CREATE TABLE mm.q(a TEXT UNIQUE)","INSERT INTO mm.q VALUES('Zoe'),('\u0141')","SELECT a FROM mm.q ORDER BY a","PRAGMA mm.encoding","CREATE TEMP TABLE tq(a TEXT UNIQUE)","INSERT INTO tq VALUES('Zoe'),('\u0141')","SELECT a FROM tq WHERE a>'A'","PRAGMA temp.encoding","PRAGMA encoding='UTF-16be'","PRAGMA encoding","SELECT hex(CAST(a AS BLOB)) FROM tq"]+IC,["PRAGMA encoding='%s'"%x,"CREATE TABLE z(a TEXT UNIQUE)","INSERT INTO z VALUES('A')"])
add("encoding of nothing",["PRAGMA user_version=0"],["PRAGMA encoding","PRAGMA encoding='UTF-16le'","PRAGMA encoding","CREATE TABLE t(a TEXT)","INSERT INTO t VALUES('x')","PRAGMA encoding","SELECT * FROM t"])
print("\n".join(o))
