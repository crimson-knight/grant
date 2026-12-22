# shut : closes that fail halfway, and connections given back in the middle of a result
{% begin %}
require "{{ env("ENGINE_ROOT").id }}/src/grant"
require "{{ env("ENGINE_ROOT").id }}/src/adapter/sqlite"
require "{{ env("ENGINE_ROOT").id }}/src/adapter/sqlite/grant_engine"
{% end %}
require "file_utils"
alias Eng = Grant::SQLite3::Engine
def go(db, sql)
  c, s = db.prepare(sql)
  return "#{c} #{db.error_message}".tap { s.finalize_statement } if c != 0
  rows = [] of String
  while (c = s.step) == 100
    rows << (0...s.column_count).join('|') { |i| s.column_text(i) }
  end
  m = c == 101 ? "" : db.error_message
  s.finalize_statement
  "#{c} #{m} #{rows}"
rescue e
  "EXC #{e.class} #{e.message}"
end
def fds; Dir.children("/dev/fd").size; end
root = File.join(Dir.tempdir, "shut#{Process.pid}")
["c", "grant"].each do |en|
  ["attached a cannot be closed", "main cannot be closed"].each do |what|
    dir = File.join(root, en, what.split[0]); {"m", "a", "b"}.each { |d| FileUtils.mkdir_p(File.join(dir, d)) }
    e = en == "c" ? Eng::LibSQLite3Engine.new.as(Eng) : Eng::GrantEngine.new.as(Eng)
    before = fds
    _, db = e.open("#{dir}/m/m.db")
    ["PRAGMA journal_mode=WAL", "CREATE TABLE z(a)", "ATTACH '#{dir}/a/a.db' AS a", "ATTACH '#{dir}/b/b.db' AS b", "PRAGMA a.journal_mode=WAL", "PRAGMA b.journal_mode=WAL", "CREATE TABLE a.t(x)", "CREATE TABLE b.t(x)", "INSERT INTO a.t VALUES(1)", "INSERT INTO b.t VALUES(1)", "BEGIN", "INSERT INTO b.t VALUES (2)", "INSERT INTO a.t VALUES (2)"].each { |q| r = go(db, q); puts "#{en} #{q} #{r}" unless r.starts_with?("101") }
    bad = what.starts_with?("main") ? "m" : "a"
    File.chmod("#{dir}/#{bad}", 0o500)
    2.times { r = begin; db.close.to_s; rescue x; "RAISES #{x.class} #{x.message.to_s.gsub(root, "")}"; end; puts "#{en} | #{what} | close -> #{r} | descriptors left #{fds - before}" }
    File.chmod("#{dir}/#{bad}", 0o700)
    _, o = Eng::GrantEngine.new.open("#{dir}/b/b.db")
    puts "   then b.db from another connection: #{go(o, "INSERT INTO t VALUES (3)")} #{go(o, "SELECT * FROM t")}"; o.close
    _, o = Eng::GrantEngine.new.open("#{dir}/m/m.db")
    puts "   then main: #{go(o, "INSERT INTO z VALUES (3)")}"; o.close
  end
end
# the pool
dir = File.join(root, "pool"); FileUtils.mkdir_p(dir)
_, mk = Eng::GrantEngine.new.open("#{dir}/p.db"); go(mk, "CREATE TABLE t(a)"); go(mk, "INSERT INTO t VALUES (1),(2),(3)"); mk.close
class Oops < Exception; end
free = ->(label : String) {
  _, o = Eng::GrantEngine.new.open("#{dir}/p.db"); r = go(o, "INSERT INTO t VALUES (9)"); go(o, "DELETE FROM t WHERE a=9"); o.close
  puts "pool | #{label} | another writer: #{r}"
}
Q = "SELECT a FROM p.t"
Grant.settings.sqlite_engine = :grant
DB.open("sqlite3:#{dir}/m.db?max_pool_size=1&initial_pool_size=1&max_idle_pool_size=1") do |db|
  db.exec "ATTACH '#{dir}/p.db' AS p"
  free.call "before"
  db.query(Q) { |rs| rs.move_next }; free.call "query block left after one row"
  begin; db.query(Q) { |rs| rs.move_next; raise Oops.new }; rescue Oops; end; free.call "exception in a query block"
  begin; db.query_each(Q) { |rs| rs.read(Int64); raise Oops.new }; rescue Oops; end; free.call "exception in query_each"
  db.query_each(Q) { |rs| rs.read(Int64); break }; free.call "break in query_each"
  db.query_one?("SELECT a FROM p.t LIMIT 1", as: Int64); free.call "query_one?"
  begin; db.query_one(Q, as: Int64); rescue x; end; free.call "query_one with more rows"
  db.scalar(Q); free.call "scalar over more rows"
  begin; db.query(Q) { |rs| rs.move_next; rs.read(Bytes) }; rescue x; end; free.call "wrong type read"
  begin; db.transaction { |tx| tx.connection.query(Q) { |rs| rs.move_next }; raise Oops.new }; rescue Oops; end; free.call "exception in a transaction that read"
  db.transaction { |tx| tx.connection.scalar(Q); tx.rollback }; free.call "rolled back transaction"
  db.using_connection { |c| rs = c.query(Q); rs.move_next; rs.close }; free.call "result closed early"
  done = Channel(Nil).new
  spawn { begin; db.query(Q) { |rs| rs.move_next; raise Oops.new }; rescue Oops; end; done.send nil }; done.receive; free.call "exception in a fiber"
  db.using_connection { |c| c.query(Q).move_next }; free.call "result never closed (as C: held)"
end
free.call "pool closed"
FileUtils.rm_rf(root)
