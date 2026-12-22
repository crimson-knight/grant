# A sound file another process keeps writing, one transaction at a time, and 40 reads beside it: counts the kinds of answer.
require "../src/grant"
require "../src/adapter/sqlite/grant_engine"
SH = Dir.glob(File.join(ARGV[0], "sqlite-amalgamation-3510000/sqlite3")).first
def sh(args : Array(String)) : String
  o = IO::Memory.new; Process.run(SH, args, output: o, error: o); o.to_s.strip
end
def kind(text : String) : String
  text == "ok" || text == "0" ? "right" : text.includes?("missing") || text.includes?("wrong #") ? "FALSE DAMAGE" : "other: #{text[0, 70]}"
end
def ask(c, sql) : String
  l = [] of String
  c.query(sql) { |r| r.each { l << r.read.to_s } }
  l.join("; ")
rescue e
  "ERROR #{e.message}"
end
TORN = "SELECT count(*) FROM %st x WHERE NOT EXISTS (SELECT 1 FROM %st y WHERE y.a = x.a)"
{"delete", "wal"}.each do |mode|
  {"C, attached", "Grant, attached", "Grant, aux. alone", "Grant, quick_check attached", "Grant, as main", "Grant, SELECT attached", "Grant, SELECT as main"}.each_with_index do |what, n|
    m = File.join(ARGV[1], "#{Process.pid}bm#{mode}#{n}.db"); a = File.join(ARGV[1], "#{Process.pid}ba#{mode}#{n}.db")
    sh([m, "CREATE TABLE u(x)"])
    sh([a, "PRAGMA journal_mode=#{mode}; CREATE TABLE t(id INTEGER PRIMARY KEY,a TEXT UNIQUE,b); WITH n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<5000) INSERT INTO t SELECT i,'k'||(i*7919%5003),zeroblob(50) FROM n"])
    script = File.join(ARGV[1], "bw.sql")
    File.write(script, ".timeout 9000\n" + "UPDATE t SET a='z'||a WHERE id%7=1; UPDATE t SET a=substr(a,2) WHERE id%7=1;\n" * 2000)
    writer = Process.new(SH, [a], input: File.open(script), output: Process::Redirect::Close, error: Process::Redirect::Close)
    counts = Hash(String, Int32).new(0)
    40.times do
      answer = if what.starts_with?("C")
                 sh(["-cmd", ".timeout 9000", "-cmd", "ATTACH '#{a}' AS aux", m, "PRAGMA integrity_check"])
               else
                 DB.connect("sqlite3:#{what.includes?("as main") ? a : m}") do |c|
                   c.exec "PRAGMA busy_timeout=9000"
                   c.exec "ATTACH '#{a}' AS aux" unless what.includes?("as main")
                   case what
                   when "Grant, aux. alone"           then ask(c, "PRAGMA aux.integrity_check")
                   when "Grant, quick_check attached" then ask(c, "PRAGMA quick_check")
                   when "Grant, SELECT attached"      then ask(c, TORN % ["aux.", "aux."])
                   when "Grant, SELECT as main"       then ask(c, TORN % ["", ""])
                   else                                    ask(c, "PRAGMA integrity_check")
                   end
                 end
               end
      counts[kind(answer)] += 1
    end
    alive = !writer.terminated?
    writer.terminate if alive
    writer.wait
    puts "#{mode} | #{what} | writer alive to the end: #{alive} | #{counts} | C afterward: #{sh([a, "PRAGMA integrity_check"])}"
  end
end
