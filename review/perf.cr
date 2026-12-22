# perf : one round. OP<tab>CPU ns per op, on an engine session in memory, statements prepared once.
require "../src/grant/sqlite_engine"
alias E = Grant::SQLiteEngine
S = E::Query::Session.new(E::Database.new(E::Pager.open_read_write(E::MemoryFileSystem.new, ":memory:")))
def ex(sql, *a)
  q = S.prepare(sql); a.each_with_index { |v, i| q.bind(i + 1, v.as(E::Value)) }
  while q.step; end
end
def m(name, n, &)
  GC.collect; a = Process.times; yield; b = Process.times
  puts "#{name}\t#{(((b.utime + b.stime) - (a.utime + a.stime)) * 1e9 / n).round(1)}"
end
def many(name, sql, n, &)
  q = S.prepare(sql)
  m(name, n) { n.times { |i| q.reset; (yield i).each_with_index { |v, k| q.bind(k + 1, v) }; while q.step; end } }
end
N = 200_000
ex "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT UNIQUE, age INT, c INT CHECK (c >= 0))"
ex "CREATE INDEX ia ON t(age)"
ex "CREATE TABLE w(k TEXT, g TEXT COLLATE NOCASE, v, PRIMARY KEY(k, g)) WITHOUT ROWID"
ex "BEGIN"
many("INSERT, tx", "INSERT INTO t VALUES (?,?,?,?)", N) { |i| [i.to_i64, "name#{(i.to_i64 * 7919) % N}", (i % 5000).to_i64, 1_i64] of E::Value }
many("INSERT without rowid, tx", "INSERT INTO w VALUES (?,?,?)", N) { |i| ["key#{(i.to_i64 * 7919) % N}", "G#{i % 9}", 1_i64] of E::Value }
ex "COMMIT"
many("SELECT 1", "SELECT 1", N * 5) { |_| [] of E::Value }
many("SELECT by id", "SELECT name FROM t WHERE id=?", N * 2) { |i| [((i.to_i64 * 7919) % N).to_i64] of E::Value }
many("SELECT by text key", "SELECT id FROM t WHERE name=?", N * 2) { |i| ["name#{(i.to_i64 * 7919) % N}"] of E::Value }
many("SELECT by int index", "SELECT count(*) FROM t WHERE age=?", N) { |i| [(i % 5000).to_i64] of E::Value }
many("SELECT by two text keys", "SELECT v FROM w WHERE k=? AND g=?", N) { |i| ["key#{(i.to_i64 * 7919) % N}", "g#{i % 9}"] of E::Value }
ex "BEGIN"
many("UPDATE a CHECKed column, tx", "UPDATE t SET c=? WHERE id=?", N) { |i| [(i % 7).to_i64, i.to_i64] of E::Value }
many("UPDATE by text key, tx", "UPDATE t SET age=? WHERE name=?", N) { |i| [(i % 70).to_i64, "name#{i}"] of E::Value }
many("DELETE by text key, tx", "DELETE FROM t WHERE name=?", N // 2) { |i| ["name#{i}"] of E::Value }
ex "COMMIT"
many("PRAGMA user_version", "PRAGMA user_version", N) { |_| [] of E::Value }
