# cost ENGINE : wall and CPU us per run of one prepared statement
{% begin %}
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/sqlite3/type"
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/sqlite3/flags"
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/sqlite3/engine"
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/grant_engine"
require "{{ env("ENGINE_ROOT").id }}/spec/support/sqlite_engine/reference_library"
{% end %}
require "file_utils"
alias Eng = Grant::SQLite3::Engine
N = 100_000
def run(db, sql)
  c, s = db.prepare(sql); raise "#{sql} #{db.error_message}" if c != 0
  while s.step == 100; end
  s.finalize_statement
end
def many(db, name, sql, n = N)
  c, s = db.prepare(sql); raise "#{sql} #{db.error_message}" if c != 0
  500.times { while s.step == 100; s.column_int64(0); end; s.reset }
  GC.collect; b = GC.stats.total_bytes; t = Time.instant; p = Process.times
  n.times { while s.step == 100; s.column_int64(0); end; s.reset }
  w = Time.instant - t; q = Process.times
  puts "#{name}\t#{(w.total_microseconds / n).round(3)}\t#{(((q.utime + q.stime) - (p.utime + p.stime)) * 1e6 / n).round(3)}\t#{((GC.stats.total_bytes - b) / n).round(1)}"
  s.finalize_statement
end
def fresh(db, name, sql, n = 20_000)
  500.times { run(db, sql) }
  t = Time.instant; p = Process.times; b = GC.stats.total_bytes
  n.times { run(db, sql) }
  w = Time.instant - t; q = Process.times
  puts "#{name}\t#{(w.total_microseconds / n).round(3)}\t#{(((q.utime + q.stime) - (p.utime + p.stime)) * 1e6 / n).round(3)}\t#{((GC.stats.total_bytes - b) / n).round(1)}"
end
dir = File.join(Dir.tempdir, "cost#{Process.pid}")
{"delete", "wal"}.each do |mode|
  d = File.join(dir, mode); FileUtils.mkdir_p(d)
  e = ARGV[0] == "c" ? Eng::LibSQLite3Engine.new.as(Eng) : Eng::GrantEngine.new.as(Eng)
  _, db = e.open("#{d}/m.db")
  run db, "PRAGMA journal_mode=#{mode}"; run db, "CREATE TABLE t(a INTEGER PRIMARY KEY, b)"; run db, "INSERT INTO t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<1000) SELECT i,i FROM n"
  many db, "#{mode} main, nothing attached", "SELECT b FROM t WHERE a = 500"
  fresh db, "#{mode} main fresh, nothing attached", "SELECT b FROM t WHERE a = 500"
  run db, "ATTACH '#{d}/p.db' AS p"; run db, "PRAGMA p.journal_mode=#{mode}"; run db, "CREATE TABLE p.u(a INTEGER PRIMARY KEY, b)"; run db, "INSERT INTO p.u SELECT * FROM t"
  many db, "#{mode} main, one attached", "SELECT b FROM main.t WHERE a = 500"
  many db, "#{mode} attached", "SELECT b FROM p.u WHERE a = 500"
  fresh db, "#{mode} attached fresh", "SELECT b FROM p.u WHERE a = 500"
  many db, "#{mode} attached, 1000 rows", "SELECT b FROM p.u", 1000
  run db, "BEGIN"; many db, "#{mode} attached, in a transaction", "SELECT b FROM p.u WHERE a = 500"; run db, "COMMIT"
  run db, "BEGIN"; many db, "#{mode} UPDATE main, one attached, tx", "UPDATE main.t SET b = b + 1 WHERE a = 500", 20_000; run db, "COMMIT"
  db.close
end
FileUtils.rm_rf(dir)
