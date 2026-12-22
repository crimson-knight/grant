# The examples of the 0.32.3 notes that use Grant's own methods.
require "./src/grant"
require "./src/adapter/sqlite/grant_engine"

class Rebuild < Grant::Schema::Migration
  migration_version 20261223000001
  class_property skip = false
  def up
    execute "CREATE TABLE new_posts(id INTEGER PRIMARY KEY, title VARCHAR(50))"
    execute "INSERT INTO new_posts SELECT id, title FROM posts#{Rebuild.skip ? " WHERE id > 1" : ""}"
    drop_table "posts"
    execute "ALTER TABLE new_posts RENAME TO posts"
    # from the notes:
    lost = adapter.open { |db| db.query_all("PRAGMA foreign_key_check", &.read(String)) }
    raise "Rows without a parent in: #{lost.uniq.join(", ")}" unless lost.empty?
  end
end

def fresh(name, *sql)
  {"", "-wal", "-shm", "-journal"}.each { |e| File.delete?("#{name}.db#{e}") }
  a = Grant::Adapter::Sqlite.new(name: name, url: "sqlite3:./#{name}.db?foreign_keys=1")
  sql.each { |q| a.open(&.exec(q)) }
  a
end

def rows(a, sql)
  a.open { |db| r = [] of String; db.query(sql) { |x| x.each { r << Array.new(x.column_count) { x.read.to_s }.join("|") } }; r }
end

def try(name)
  yield
  puts "   #{name}: ran"
rescue e
  puts "   #{name}: #{e.class} #{e.message.to_s.lines.first?}"
end

SCHEMA = "SELECT name, sql FROM sqlite_schema"
puts "=api"
{false, true}.each do |skip|
  a = fresh("m", "CREATE TABLE posts(id INTEGER PRIMARY KEY, title VARCHAR(50))", "CREATE TABLE comments(post_id REFERENCES posts(id) ON DELETE CASCADE)", "INSERT INTO posts VALUES (1, 'a'), (2, 'b')", "INSERT INTO comments VALUES (1), (2)")
  Rebuild.skip = skip
  try("3 migration, #{skip ? "a parent not copied" : "all copied"}") { Grant::Schema::MigrationContext.for(a, Rebuild, verbose: false).migrate }
  puts "   posts #{rows(a, "SELECT * FROM posts")} comments #{rows(a, "SELECT * FROM comments")} keys #{rows(a, "PRAGMA foreign_keys")}"
end
puts "=renames"
index = %(CREATE UNIQUE INDEX %s ON %s("email" COLLATE NOCASE DESC))
a = fresh("i", "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT, n TEXT)", index % {"ci", "users"}, "CREATE INDEX plain ON users(n)")
s = Grant::Schema::AdapterStatements.new(a)
saved = rows(a, SCHEMA)
try("5 rename_index") { s.rename_index(:users, "ci", "ci2") }
puts "   before #{saved}", "   after  #{rows(a, SCHEMA)}"
try("5 as the notes say: drop it, run the saved SQL with the new name") { s.transaction { s.execute(%(DROP INDEX "ci2")); s.execute(index % {"ci2", "users"}) } }
puts "   now    #{rows(a, SCHEMA)}"
try("5 Bob@x") { a.open(&.exec("INSERT INTO users(email) VALUES ('Bob@x')")) }
try("5 BOB@x") { a.open(&.exec("INSERT INTO users(email) VALUES ('BOB@x')")) }
try("5 neighbor: an ordinary index, plain") { s.rename_index(:users, "plain", "plain2") }
puts "   #{rows(a, SCHEMA)}"
{"rename_table", "rename_column"}.each do |how|
  a = fresh("j", "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT)", index % {"index_users_on_email", "users"}, index % {"own_name", "users"})
  s = Grant::Schema::AdapterStatements.new(a)
  try("5 #{how}") { how == "rename_table" ? s.rename_table(:users, :people) : s.rename_column(:users, :email, :mail) }
  puts "   #{rows(a, SCHEMA)}"
end
a = fresh("k", "CREATE TABLE users(id INTEGER PRIMARY KEY, nc TEXT COLLATE NOCASE, email TEXT)", "CREATE UNIQUE INDEX on_nc ON users(nc)", index % {"ci", "users"})
puts "   schema dump: #{Grant::Schema::Dumper.dump(a).lines.select(&.includes?("index")).map(&.strip)}"
Grant::Schema.format = :sql
io = IO::Memory.new
try("5 structure file, format #{Grant::Schema.format}") { Grant::Schema::Dumper.dump_structure(a, io) }
puts "   #{io.to_s.lines.select(&.includes?("NOCASE")).map(&.strip)}"
puts "=others"
a = fresh("o", "CREATE TABLE t(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, CHECK(channel IN ('email', 'sms')))", %(CREATE TABLE u(id INTEGER PRIMARY KEY, email TEXT, kind TEXT)), %(CREATE UNIQUE INDEX index_u_on_email ON u(email) WHERE kind <> "mail"))
s = Grant::Schema::AdapterStatements.new(a)
look = %(SELECT name, sql FROM sqlite_schema WHERE sql LIKE '%email%' OR sql LIKE '%"mail"%')
puts "   #450 search: #{rows(a, look).size} of 3 rows"
try("#450 rename_column") { s.rename_column(:t, :email, :mail) }
try("#519 rename_column") { s.rename_column(:u, :email, :mail) }
puts "   #{rows(a, SCHEMA)}"
try("#450 insert 'email'") { a.open(&.exec("INSERT INTO t(channel) VALUES ('email')")) }
a = fresh("q", "CREATE TABLE t(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, CONSTRAINT ck CHECK(channel IN ('email', 'sms')))")
s = Grant::Schema::AdapterStatements.new(a)
try("#475 remove_column") { s.remove_column(:t, :email) }
puts "   #{rows(a, "SELECT name, sql FROM sqlite_schema WHERE tbl_name = 't'")}"
a.open(&.exec("INSERT INTO t(channel) VALUES ('fax'), ('sms'), (NULL)"))
puts "   rows to correct: #{rows(a, "SELECT * FROM t WHERE NOT (channel IN ('email', 'sms'))")}"
a.open(&.exec("DELETE FROM t WHERE channel = 'fax'"))
try("#475 add_check_constraint") { s.add_check_constraint :t, "channel IN ('email', 'sms')", name: "ck" }
try("#475 insert fax") { a.open(&.exec("INSERT INTO t(channel) VALUES ('fax')")) }
a = fresh("r", "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b INT CHECK(b > a))")
s = Grant::Schema::AdapterStatements.new(a)
try("#473 remove_column") { s.remove_column :t, :a }
try("#473 insert") { a.open(&.exec("INSERT INTO t(b) VALUES (2)")) }
try("#473 add_column") { s.add_column :t, :a, :integer }
try("#473 insert") { a.open(&.exec("INSERT INTO t(b) VALUES (2)")) }
a = fresh("v", "CREATE TABLE t(a, b)", "CREATE VIEW v AS SELECT a, b AS c FROM t")
a.open { |db| puts "   #547 #{db.query("SELECT * FROM v LIMIT 0") { |result| result.column_names }}" }
a = fresh("w", "CREATE TABLE posts(id INTEGER PRIMARY KEY, n INTEGER)", "CREATE TABLE log(x)", "CREATE TRIGGER g AFTER INSERT ON posts BEGIN INSERT INTO log VALUES (new.id); END")
s = Grant::Schema::AdapterStatements.new(a)
triggers = "SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND tbl_name = 'posts'"
kept = rows(a, triggers)
try("#500 change_column") { s.change_column :posts, :n, :string }
puts "   triggers left #{rows(a, triggers)}"
try("#500 made again") { s.execute(kept.first) }
puts "   triggers now #{rows(a, triggers).size}"
a = fresh("x", "CREATE TABLE posts(id INTEGER PRIMARY KEY)", "CREATE TABLE log(x)")
DB.connect("sqlite3:./x.db") { |c| c.exec "CREATE TEMP TABLE posts(id)"; c.exec "CREATE TRIGGER g AFTER INSERT ON main.posts BEGIN INSERT INTO log VALUES (new.id); END" }
puts "   #466 beside a TEMP table of the name, after reopening: #{rows(a, triggers).size} trigger"
