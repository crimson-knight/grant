# The schema argument of pragma_integrity_check() and pragma_quick_check(): its answers beside C, and beside a writer. gap REF TMP
require "../src/grant"
require "../src/adapter/sqlite/grant_engine"
SH = Dir.glob(File.join(ARGV[0], "sqlite-amalgamation-3510000/sqlite3")).first
def sh(args : Array(String)) : String
  o = IO::Memory.new; Process.run("timeout", ["30", SH] + args, output: o, error: o); o.to_s.strip.gsub("\n", "; ")
end
def ask(c, sql) : String
  l = [] of String
  c.query(sql) { |r| r.each { l << r.read.to_s } }
  l.join("; ")
rescue e
  "ERROR #{e.message}"
end
def path(n : String) : String; File.join(ARGV[1], "gap#{Process.pid}#{n}.db"); end
T5 = "CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b); WITH n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<5000) INSERT INTO t SELECT i,'k'||(i*7919%5003),zeroblob(50) FROM n"
FORMS = ["pragma_integrity_check('t','main')", "pragma_integrity_check('','main')", "pragma_integrity_check(NULL,'main')", "pragma_integrity_check('t','y')", "pragma_quick_check('t','y')", "pragma_integrity_check('t','x')", "pragma_integrity_check('t')", "pragma_integrity_check"]
# 1. x holds a fault, main and y are sound
m, x, y = path("m"), path("x"), path("y")
{m, x, y}.each { |f| sh([f, "CREATE TABLE t(id INTEGER PRIMARY KEY,a,b); INSERT INTO t VALUES(1,NULL,2)"]) }
sh(["-cmd", ".dbconfig defensive off", x, "PRAGMA writable_schema=ON; UPDATE sqlite_schema SET sql='CREATE TABLE t(id INTEGER PRIMARY KEY,a NOT NULL,b)'"])
DB.connect("sqlite3:#{m}") do |c|
  c.exec "ATTACH '#{x}' AS x"; c.exec "ATTACH '#{y}' AS y"
  FORMS.each { |f| puts "fault in x | #{f} | Grant #{ask(c, "SELECT * FROM #{f}")} | C #{sh(["-cmd", "ATTACH '#{x}' AS x", "-cmd", "ATTACH '#{y}' AS y", m, "SELECT * FROM #{f}"])}" }
end
# 2. everything sound, another process writes x
{"delete", "wal"}.each do |mode|
  FORMS.each_with_index do |f, n|
    m, x, y = {"m", "x", "y"}.map { |k| path("#{mode}#{n}#{k}") }
    {m, x, y}.each { |p| sh([p, "PRAGMA journal_mode=#{mode}; #{T5}"]) }
    script = path("s"); File.write(script, ".timeout 9000\n" + "UPDATE t SET a='z'||a WHERE id%7=1; UPDATE t SET a=substr(a,2) WHERE id%7=1;\n" * 3000)
    writer = Process.new("timeout", ["120", SH, x], input: File.open(script), output: Process::Redirect::Close, error: Process::Redirect::Close)
    counts = Hash(String, Int32).new(0)
    40.times do
      DB.connect("sqlite3:#{m}") do |c|
        c.exec "PRAGMA busy_timeout=9000"; c.exec "ATTACH '#{x}' AS x"; c.exec "ATTACH '#{y}' AS y"
        a = ask(c, "SELECT * FROM #{f}"); counts[a == "ok" ? a : a[0, 60].gsub(/\d+/, "N")] += 1
      end
    end
    alive = !writer.terminated?; writer.terminate if alive; writer.wait
    puts "writer on x | #{mode} | #{f} | alive to the end #{alive} | #{counts} | C afterward: #{sh([x, "PRAGMA integrity_check"])}"
    STDOUT.flush
  end
end
