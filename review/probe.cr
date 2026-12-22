# Small cases on both engines, each step timed. probe REF TMP CASE ENGINE
require "file_utils"
require "../src/grant"
require "../src/adapter/sqlite/grant_engine"
require "../src/grant/drivers/sqlite3/libsqlite3"
alias Engine = Grant::SQLite3::Engine
SH = Dir.glob(File.join(ARGV[0], "sqlite-amalgamation-3510000/sqlite3")).first
W = File.join(ARGV[1], "probe#{Process.pid}"); Dir.mkdir_p(W)
E = ARGV[3] == "grant" ? Engine::GrantEngine.new : Engine::LibSQLite3Engine.new
T0 = Time.monotonic
def log(s); puts "#{(Time.monotonic - T0).total_seconds.round(2)} #{s}"; STDOUT.flush; end
def sh(f, sql) : String
  o = IO::Memory.new; Process.run("timeout", ["20", SH, f], input: IO::Memory.new(sql), output: o, error: o); o.to_s.strip.gsub("\n", "; ")
end
def ask(d : Engine::Database, sql : String) : String
  code, st = d.prepare(sql)
  return "ERR #{code} #{d.error_message}" unless code == Engine::OK_CODE
  l = step(d, st); st.finalize_statement; l
end
def step(d, st) : String
  l = [] of String
  while (code = st.step) == Engine::ROW_CODE
    l << (0...st.column_count).join('|') { |i| st.column_type(i).null? ? "NULL" : st.column_text(i) }
  end
  code == Engine::DONE_CODE ? l.join("; ")[0, 160] : "ERR #{code} #{d.error_message}"
end
def open(path) : Engine::Database
  E.open(path)[1]
end
def file(n) : String; File.join(W, n); end
case ARGV[2]
when "held-wal", "held-delete"
  mode = ARGV[2].lchop("held-")
  m, a = file("m.db"), file("a.db"); {m, a}.each { |f| sh(f, "PRAGMA journal_mode=#{mode}; CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b); WITH n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1500) INSERT INTO t SELECT i,'k'||i,i FROM n;") }
  d = open(m); ask(d, "PRAGMA busy_timeout=300"); log "attach #{ask(d, "ATTACH '#{a}' AS x")}"
  log "check #{ask(d, "PRAGMA integrity_check")}"; log "write #{sh(a, "UPDATE t SET b=1 WHERE id=1;")}"; log "checkpoint #{sh(a, "PRAGMA wal_checkpoint(TRUNCATE);")}"
  _, st = d.prepare("PRAGMA integrity_check"); st.step; st.finalize_statement; log "abandoned; write #{sh(a, "UPDATE t SET b=2 WHERE id=1;")}"
  ["BEGIN", "UPDATE x.t SET a='q'||a WHERE id%3=0", "DELETE FROM x.t WHERE id%5=0", "PRAGMA integrity_check", "PRAGMA x.quick_check", "ROLLBACK", "PRAGMA integrity_check", "BEGIN", "PRAGMA integrity_check"].each { |s| log "#{s}: #{ask(d, s)}" }
  log "write beside a read transaction #{sh(a, "UPDATE t SET b=3 WHERE id=1;")}"; log "COMMIT #{ask(d, "COMMIT")}"; log "write #{sh(a, "UPDATE t SET b=4 WHERE id=1;")}"
  h = Process.new("timeout", ["60", SH, a], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Inherit)
  h.input.puts "PRAGMA locking_mode=EXCLUSIVE;\nBEGIN EXCLUSIVE;\nUPDATE t SET b=9 WHERE id=9;\nSELECT 'held';"; h.input.flush
  2.times { log "holder says #{h.output.gets}" }
  ["PRAGMA integrity_check", "PRAGMA main.integrity_check", "SELECT count(*) FROM x.t", "UPDATE x.t SET b=1 WHERE id=2"].each { |s| log "while held, #{s}: #{ask(d, s)}" }
  h.input.close; h.wait; log "holder gone"; log "check #{ask(d, "PRAGMA integrity_check")}"; log "close #{d.close}"
when "first-wal", "first-delete", "writer-wal", "writer-delete"
  who, mode = ARGV[2].split('-')
  {300, 3000}.each do |ms|
    m, a = file("m#{ms}.db"), file("a#{ms}.db"); {m, a}.each { |f| sh(f, "PRAGMA journal_mode=#{mode}; CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b); WITH n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1500) INSERT INTO t SELECT i,'k'||i,i FROM n;") }
    d = open(m); ask(d, "PRAGMA busy_timeout=#{ms}")
    log "timeout #{ms}: attach before #{ask(d, "ATTACH '#{a}' AS x")}, check #{ask(d, "PRAGMA integrity_check")}" if who == "writer"
    h = Process.new("timeout", ["40", SH, a], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Inherit)
    h.input.puts(who == "first" ? "PRAGMA locking_mode=EXCLUSIVE;\nBEGIN EXCLUSIVE;\nUPDATE t SET b=9 WHERE id=9;\nSELECT 'held';\nSELECT 'end';" : "SELECT 'x';\nBEGIN IMMEDIATE;\nUPDATE t SET b=9 WHERE id=9;\nSELECT 'held';\nSELECT 'end';"); h.input.flush
    while (line = h.output.gets) && line != "end"
      log "holder says #{line}"
    end
    list = ["PRAGMA integrity_check", "PRAGMA x.quick_check", "SELECT * FROM pragma_integrity_check", "PRAGMA main.integrity_check", "SELECT count(*) FROM x.t", "UPDATE x.t SET b=1 WHERE id=2", "PRAGMA foreign_key_check"]
    list.unshift("ATTACH '#{a}' AS x") if who == "first"
    list.each { |s| log "while held, #{s}: #{ask(d, s)}" }
    # let go while a statement waits
    ask(d, "PRAGMA busy_timeout=8000"); letter = Process.new("sh", ["-c", "sleep 2; kill #{h.pid}"]); log "let go in 2 s, UPDATE: #{ask(d, "UPDATE x.t SET b=1 WHERE id=2")}, check: #{ask(d, "PRAGMA integrity_check")}"; letter.wait
    h.input.close; h.wait; log "holder gone"; list.each { |s| log "free, #{s}: #{ask(d, s)}" }; log "close #{d.close}; C reads #{sh(a, "PRAGMA integrity_check; SELECT b FROM t WHERE id IN (2,9);")}"
  end
when "restore"
  {"same schema, UTF-16le" => {"CREATE TABLE t(a TEXT)", "PRAGMA encoding='UTF-16le'; CREATE TABLE t(a TEXT); INSERT INTO t VALUES('Zoe'),('Ł'),('z'),('ā');", ["SELECT count(*) FROM t WHERE a>='Zoe'", "SELECT group_concat(a) FROM (SELECT a FROM t ORDER BY a)", "DELETE FROM t WHERE a>='Zoe'", "SELECT count(*) FROM t"]},
   "UTF-8, tables in another order" => {"CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES('old a'); INSERT INTO b VALUES('old b')", "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES('new a'); INSERT INTO b VALUES('new b');", ["SELECT * FROM a", "SELECT * FROM b", "INSERT INTO a VALUES('written to a')", "SELECT * FROM a", "SELECT * FROM b", "DELETE FROM a"]},
   "UTF-8, columns in another order" => {"CREATE TABLE a(x,y); INSERT INTO a VALUES('x','y')", "CREATE TABLE a(y,x); INSERT INTO a VALUES('y','x');", ["SELECT x FROM a", "UPDATE a SET x='new x'", "SELECT x,y FROM a"]}}.each_with_index do |(name, (before, source, list)), n|
    f = file("s#{n}.db"); sh(f, source); s = open(f); d = open(":memory:"); before.split("; ").each { |q| ask(d, q) }
    kept = list.map { |q| {q, d.prepare(q)[1]} }
    kept.each { |q, st| step(d, st) if q.starts_with?("SELECT"); st.reset }
    log "#{name}: copy #{s.backup_to(d)}"
    kept.each { |q, st| log "   #{q} -> #{step(d, st)}"; st.reset }
    log "   prepared again: #{list.select(&.starts_with?("SELECT")).map { |q| ask(d, q) }}  #{ask(d, "PRAGMA integrity_check")}"
  end
when "restore2"
  # old plans over other kinds of pages; the target is a file that another process also has open
  {"index page is now a table" => {"CREATE TABLE a(x); CREATE INDEX i ON a(x); CREATE TABLE c(y); INSERT INTO a VALUES('o')", "CREATE TABLE a(x); CREATE TABLE b(x); CREATE INDEX i ON b(x); INSERT INTO a VALUES('new a'); INSERT INTO b VALUES('new b')"},
   "table page is now an index" => {"CREATE TABLE b(x); CREATE TABLE a(x)", "CREATE TABLE b(x); CREATE INDEX i ON b(x); CREATE TABLE a(x); INSERT INTO a VALUES('new a'); INSERT INTO b VALUES('new b')"},
   "page is past the end" => {"CREATE TABLE b(x); CREATE TABLE c(x); CREATE TABLE a(x)", "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES('new a'); INSERT INTO b VALUES('new b'); PRAGMA user_version=1"},
   "an index more, same tables" => {"CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES('o')", "CREATE TABLE a(x); CREATE UNIQUE INDEX i ON a(x); INSERT INTO a VALUES('new a')"}}.each_with_index do |(name, (before, source)), n|
    {"delete", "wal"}.each do |mode|
      {"INSERT INTO a VALUES('new a')", "UPDATE a SET x='z'", "DELETE FROM a"}.each_with_index do |q, k|
        f, g = file("s#{n}#{mode}#{k}.db"), file("d#{n}#{mode}#{k}.db")
        sh(f, source); sh(g, "PRAGMA journal_mode=#{mode}; #{before}")
        # one schema cookie on both sides, as two histories of equal length give
        {f, g}.each { |x| sh(x, "PRAGMA schema_version=77") }
        s = open(f); d = open(g); st = d.prepare(q)[1]; step(d, st); st.reset
        copied = s.backup_to(d); r = step(d, st); st.finalize_statement
        log "#{name} | #{mode} | #{q}: copy #{copied}, then #{r} | C: #{sh(g, "PRAGMA integrity_check; SELECT 'a',* FROM a; SELECT 'b',* FROM b;")[0, 330]}"
        d.close; s.close
      end
    end
  end
when "restore3"
  # another process with the file open: C's shell, and a second connection of this engine
  {"delete", "wal"}.each do |mode|
    f, g = file("s#{mode}.db"), file("d#{mode}.db")
    sh(f, "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES('new a'); INSERT INTO b VALUES('new b'); PRAGMA schema_version=77")
    sh(g, "PRAGMA journal_mode=#{mode}; CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES('old a'); INSERT INTO b VALUES('old b'); PRAGMA schema_version=77")
    h = Process.new("timeout", ["30", SH, g], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Inherit)
    h.input.puts "SELECT x FROM a;\nSELECT 'end';"; h.input.flush
    while (l = h.output.gets) && l != "end"
      log "#{mode}: shell before #{l}"
    end
    d = open(g); e = open(g); ask(e, "SELECT * FROM a"); st = e.prepare("SELECT * FROM a")[1]; step(e, st); st.reset; s = open(f)
    log "#{mode}: copy #{s.backup_to(d)}, cookie #{ask(d, "PRAGMA schema_version")}"
    log "#{mode}: second connection, kept statement #{step(e, st)}, new statement #{ask(e, "SELECT * FROM a")}"; st.reset
    h.input.puts "SELECT x FROM a;\nINSERT INTO a VALUES('for a');\nDELETE FROM a WHERE x='new b';\nSELECT 'end';"; h.input.flush
    while (l = h.output.gets) && l != "end"
      log "#{mode}: shell after #{l}"
    end
    h.input.close; h.wait; st.finalize_statement; {d, e, s}.each(&.close)
    log "#{mode}: a new C process: #{sh(g, "PRAGMA integrity_check; SELECT 'a',* FROM a; SELECT 'b',* FROM b;")}"
  end
when "restore4"
  # the way an application does it: crystal-db's own statement cache and Connection#dump
  f = file("s.db"); sh(f, "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES('new a'); INSERT INTO b VALUES('new b')")
  DB.connect("sqlite3::memory:") do |c|
    c.exec "CREATE TABLE a(x)"; c.exec "CREATE TABLE b(x)"; c.exec "INSERT INTO a VALUES(?)", "old a"; c.exec "DELETE FROM a"
    DB.connect("sqlite3:#{f}") { |x| x.as(Grant::SQLite3::Connection).dump(c.as(Grant::SQLite3::Connection)) }
    c.exec "INSERT INTO a VALUES(?)", "for a"; log "after INSERT: a #{c.query_all("SELECT x FROM  a", as: String)} b #{c.query_all("SELECT x FROM  b", as: String)}"
    c.exec "DELETE FROM a"; log "after DELETE FROM a: a #{c.query_all("SELECT x FROM a ", as: String)} b #{c.query_all("SELECT x FROM b ", as: String)}"
  end
when "detach2"
  {"delete", "wal"}.each do |mm|
    {"delete", "wal"}.each do |am|
      {"BEGIN", "SAVEPOINT s", ""}.each do |start|
        {"nothing" => [] of String, "CREATE of a table that exists" => ["CREATE TABLE new.t(a TEXT PRIMARY KEY,b)"], "CREATE IF NOT EXISTS" => ["CREATE TABLE IF NOT EXISTS new.t(a)"],
         "failed CREATE, then failed INSERT" => ["CREATE TABLE new.t(a TEXT PRIMARY KEY,b)", "INSERT OR IGNORE INTO new.t SELECT 1,2 FROM main.t"], "CREATE INDEX that exists" => ["CREATE INDEX new.i ON t(a)"], "DROP of a missing table" => ["DROP TABLE new.nosuch"], "DROP IF EXISTS, missing" => ["DROP TABLE IF EXISTS new.nosuch"],
         "INSERT that breaks UNIQUE" => ["INSERT INTO new.t VALUES(1,'k',1)"], "an INSERT" => ["INSERT INTO new.t VALUES(5,'n',1)"], "a SELECT" => ["SELECT count(*) FROM new.t"], "a SELECT of one row, sorted" => ["SELECT a FROM new.t WHERE id=1 ORDER BY a"], "ALTER that fails" => ["ALTER TABLE new.t RENAME TO u"], "PRAGMA table_info" => ["PRAGMA new.table_info(t)"]}.each do |name, list|
          m, a = file("m.db"), file("a.db"); {m, a}.each { |f| {f, f + "-wal", f + "-shm", f + "-journal"}.each { |x| File.delete?(x) } }
          sh(m, "PRAGMA journal_mode=#{mm}; CREATE TABLE t(id INTEGER PRIMARY KEY,a,b); INSERT INTO t VALUES(1,'k',1);")
          sh(a, "PRAGMA journal_mode=#{am}; CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b); CREATE INDEX i ON t(b); CREATE TABLE u(x); INSERT INTO t VALUES(1,'k',1);")
          d = open(m); ask(d, "SELECT count(*) FROM t"); ask(d, start) unless start.empty?; ask(d, "ATTACH '#{a}' AS new")
          l = list.map { |q| ask(d, q)[0, 60] }; r = ask(d, "DETACH new"); e = start.empty? ? "" : ask(d, "COMMIT"); again = ask(d, "DETACH new")
          puts "main #{mm} | new #{am} | #{start} | #{name}: #{l} | DETACH: #{r.presence || "done"} | COMMIT: #{e} | DETACH again: #{again.presence || "done"}"; d.close
        end
      end
    end
  end
when "detach"
  a = file("a.db"); sh(a, "CREATE TABLE t(a,b,c,d); INSERT INTO t VALUES(1,2,3,4);")
  {"nothing used" => [] of String, "a CREATE that fails" => ["CREATE TABLE new.t(a)"], "an INSERT that fails" => ["INSERT INTO new.t VALUES(1)"], "PRAGMA encoding" => ["PRAGMA new.encoding"], "a SELECT" => ["SELECT * FROM new.t"]}.each do |name, list|
    d = open(":memory:"); ask(d, "CREATE TABLE u(x)")
    l = (["BEGIN", "ATTACH '#{a}' AS new"] + list + ["DETACH new"]).map { |q| ask(d, q) }; log "#{name}: #{l}"
  end
end
FileUtils.rm_rf(W)
