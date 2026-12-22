# The check, ATTACH and the order of text at the seam with #539, through the driver (Grant) and C's shell in other processes. seam REF TMP
require "../src/grant"
require "../src/adapter/sqlite/grant_engine"
SH = Dir.glob(File.join(ARGV[0], "sqlite-amalgamation-3510000/sqlite3")).first
W = File.join(ARGV[1], "seam#{Process.pid}"); Dir.mkdir_p(W)
def sh(f, sql) : String
  o = IO::Memory.new; Process.run(SH, [f], input: IO::Memory.new(sql), output: o, error: o); o.to_s.strip.gsub("\n", "; ")
end
def rows(c, sql) : String
  l = [] of String
  c.query(sql) { |r| r.each { l << Array.new(r.column_count) { r.read.to_s }.join("|") } }
  l.first(5).join("; ") + (l.size > 5 ? " ...#{l.size}" : "")
rescue e
  "ERROR #{e.message}"
end
def attempt(c, sql) : String
  c.exec sql
  "done"
rescue e
  "ERROR #{e.message}"
end
def say(name, *l); puts "#{name}: #{l.join(" / ")}"; STDOUT.flush; end
def file(n) : String; File.join(W, n + ".db"); end
def run(name, &)
  yield
rescue e
  puts "#{name}: EXCEPTION #{e.class} #{e.message}"
end
BAD = "PRAGMA writable_schema=ON; CREATE TABLE b(a); INSERT INTO b VALUES(NULL); UPDATE sqlite_schema SET sql='CREATE TABLE b(a NOT NULL)' WHERE name='b';"
K = [0]
def fresh(mode, enc, extra = "") : String
  K[0] += 1; f = file("f#{K[0]}")
  sh(f, "PRAGMA encoding='#{enc}'; PRAGMA journal_mode=#{mode}; CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b); WITH n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1500) INSERT INTO t SELECT i,char(200+i%300)||'k'||(i*7919%5003),zeroblob(40) FROM n; #{extra}")
  f
end
CHECKS = ["PRAGMA integrity_check", "PRAGMA quick_check", "SELECT * FROM pragma_integrity_check", "PRAGMA x.integrity_check", "PRAGMA integrity_check(b)", "PRAGMA integrity_check(1)"]
{"delete", "wal"}.each do |mode|
  {"UTF-8", "UTF-16le", "UTF-16be"}.each do |enc|
    at = "#{mode} #{enc}"
    m = fresh(mode, enc); good = fresh(mode, enc); bad = fresh(mode, enc, BAD)
    CHECKS.each do |sql|
      run("#{at} #{sql}") do
        DB.connect("sqlite3:#{m}") do |c|
          before = rows(c, sql); c.exec "ATTACH '#{good}' AS y"; one = rows(c, sql); c.exec "ATTACH '#{bad}' AS x"; two = rows(c, sql); again = rows(c, sql)
          c.exec "DETACH x"; three = rows(c, sql); c.exec "DETACH y"; c.exec "ATTACH '#{bad}' AS x"; four = rows(c, sql)
          say "1 cached #{at} #{sql}", before, one, two, again, three, four
        end
        say "  C #{sql}", sh(m, "#{sql}; ATTACH '#{good}' AS y; #{sql}; ATTACH '#{bad}' AS x; #{sql}; DETACH x; #{sql}; DETACH y; ATTACH '#{bad}' AS x; #{sql}")
      end
    end
    run("2 #{at}") do
      a = fresh(mode, enc)
      DB.connect("sqlite3:#{m}") do |c|
        c.exec "ATTACH '#{a}' AS x"
        l = [rows(c, "PRAGMA integrity_check")]
        ["CREATE INDEX ib ON t(b,a)", "DROP TABLE t; CREATE TABLE t(z)", BAD, "DROP TABLE b", "CREATE TABLE t2(a TEXT PRIMARY KEY) WITHOUT ROWID; INSERT INTO t2 VALUES('ÿ'),('Ā'),('z')"].each { |s| e = sh(a, s); l << rows(c, "PRAGMA integrity_check") + (e.empty? ? "" : " [#{e}]"); l << rows(c, "SELECT * FROM pragma_quick_check") }
        l << rows(c, "SELECT a FROM x.t2 WHERE a>='z' ORDER BY a")
        say "2 schema changed by another process #{at}", l.join(" / ")
      end
    end
    run("3 #{at}") do
      a = fresh(mode, enc); {"ATTACH first", "TEMP first", "SELECT first"}.each do |what|
        mm = fresh("delete", enc)
        holder = Process.new(SH, [mm], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Close)
        holder.input.puts "BEGIN EXCLUSIVE; SELECT 'held';"; holder.input.flush; holder.output.gets
        c = DB.connect("sqlite3:#{mm}"); l = [] of String
        spawn { sleep 0.3.seconds; holder.input.puts "COMMIT;"; holder.input.close }
        Fiber.yield
        begin
          l << attempt(c, "PRAGMA busy_timeout=4000")
          l << attempt(c, "CREATE TEMP TABLE tt(a TEXT PRIMARY KEY)") if what == "TEMP first"
          rows(c, "SELECT 1") if what == "SELECT first"
          l << "attach " + attempt(c, "ATTACH '#{a}' AS x")
          sleep 0.5.seconds
          l << "again " + attempt(c, "ATTACH '#{a}' AS x2")
          l << rows(c, "SELECT count(*) FROM t"); l << rows(c, "PRAGMA encoding")
          c.exec "CREATE TEMP TABLE IF NOT EXISTS tt(a TEXT PRIMARY KEY)"; c.exec "INSERT OR IGNORE INTO tt SELECT a FROM t"
          l << rows(c, "SELECT count(*) FROM t JOIN tt ON tt.a=t.a"); l << rows(c, "SELECT count(*) FROM tt WHERE a>='z'") + "=" + rows(c, "SELECT count(*) FROM t WHERE a>='z'") ; l << rows(c, "PRAGMA integrity_check")
        ensure
          c.close
        end
        holder.wait
        say "3 main locked at open, #{what} #{at}", l.join(" / ")
      end
    end
    run("5 #{at}") do
      a = fresh(mode, enc)
      DB.connect("sqlite3:#{m}") do |c|
        c.exec "PRAGMA busy_timeout=300"; c.exec "ATTACH '#{a}' AS x"; l = [] of String
        l << rows(c, "PRAGMA integrity_check") + " other writes: [" + sh(a, "UPDATE t SET b=1 WHERE id=1;") + "] checkpoint [" + sh(a, "PRAGMA wal_checkpoint(TRUNCATE);") + "]"
        c.query("PRAGMA integrity_check") { |r| r.move_next }
        l << "abandoned, other writes: [" + sh(a, "UPDATE t SET b=2 WHERE id=1;") + "]"
        c.exec "BEGIN"; c.exec "UPDATE x.t SET a='Ł'||a WHERE id%3=0"; c.exec "DELETE FROM x.t WHERE id%5=0"
        l << "in a transaction " + rows(c, "PRAGMA integrity_check") + " " + rows(c, "PRAGMA x.quick_check"); c.exec "ROLLBACK"
        l << "after rollback " + rows(c, "PRAGMA integrity_check")
        c.exec "BEGIN"; l << "read in a transaction " + rows(c, "PRAGMA integrity_check") + ", other writes: [" + sh(a, "UPDATE t SET b=3 WHERE id=1;") + "]"; c.exec "COMMIT"
        l << "then: [" + sh(a, "UPDATE t SET b=4 WHERE id=1;") + "]"
        if mode == "delete" # WAL: probe.cr
        holder = Process.new(SH, [a], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Close)
        holder.input.puts "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; UPDATE t SET b=9 WHERE id=9; SELECT 'held';"; holder.input.flush; 2.times { holder.output.gets }
        l << "file held: " + rows(c, "PRAGMA integrity_check") + " | main alone " + rows(c, "PRAGMA main.integrity_check"); holder.input.close; holder.wait
        l << "free again: " + rows(c, "PRAGMA integrity_check")
        end
        say "5 locks #{at}", l.join(" / ")
      end
    end
    run("8 #{at}") do
      files = Array.new(10) { fresh(mode, enc) }
      DB.connect("sqlite3:#{m}") { |c| files.each_with_index { |f, i| c.exec "ATTACH '#{f}' AS a#{i}" }; say "8 ten files #{at}", rows(c, "PRAGMA integrity_check"), rows(c, "SELECT count(*) FROM a9.t JOIN a0.t USING(a)") }
    end
    run("9 #{at}") do
      DB.connect("sqlite3::memory:") do |c|
        c.exec "CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b)"; c.exec "CREATE TEMP TABLE tt(a TEXT PRIMARY KEY)"; q = "SELECT count(*) FROM t WHERE a>='z' AND a<'ā'"; x = rows(c, q)
        DB.connect("sqlite3:#{m}") { |s| s.as(Grant::SQLite3::Connection).dump(c.as(Grant::SQLite3::Connection)) }
        say "9 restored #{at}", x, rows(c, q), rows(c, "PRAGMA encoding"), rows(c, "PRAGMA integrity_check"), "C " + sh(m, q)
      end
    end
  end
end
# 4: beside a writer in another process, two attached files, each form
{"delete", "wal"}.each do |mode|
  {"UTF-8", "UTF-16le"}.each do |enc|
    ["PRAGMA integrity_check", "PRAGMA quick_check", "SELECT * FROM pragma_integrity_check", "PRAGMA x.integrity_check", "PRAGMA integrity_check(t)"].each do |sql|
      m = file("w#{K[0] += 1}"); sh(m, "PRAGMA encoding='#{enc}'; CREATE TABLE u(x);"); a = fresh(mode, enc); b = fresh(mode, enc)
      script = file("s"); File.write(script, ".timeout 9000\nATTACH '#{b}' AS o;\n" + "BEGIN IMMEDIATE; UPDATE main.t SET a='z'||a WHERE id%7=1; UPDATE o.t SET a='z'||a WHERE id%5=1; COMMIT; UPDATE t SET a=substr(a,2) WHERE id%7=1; UPDATE o.t SET a=substr(a,2) WHERE id%5=1;\n" * 4000)
      writer = Process.new(SH, [a], input: File.open(script), output: Process::Redirect::Close, error: Process::Redirect::Close)
      counts = Hash(String, Int32).new(0)
      DB.connect("sqlite3:#{m}") do |c|
        c.exec "PRAGMA busy_timeout=9000"; c.exec "ATTACH '#{a}' AS x"; c.exec "ATTACH '#{b}' AS y"
        40.times { counts[rows(c, sql)[0, 60]] += 1 }
      end
      alive = !writer.terminated?; writer.terminate if alive; writer.wait
      say "4 beside a writer #{mode} #{enc} #{sql}", "writing to the end #{alive}", counts, "C after: #{sh(a, "PRAGMA integrity_check")} #{sh(b, "PRAGMA integrity_check")}"
    end
  end
end
