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

class InTransaction < Grant::Schema::Migration
  migration_version 20261223000002
  class_property body : Proc(Grant::Schema::Migration, Nil) = ->(m : Grant::Schema::Migration) { nil }
  def up
    InTransaction.body.call(self)
  end
end

class Without < Grant::Schema::Migration
  migration_version 20261223000003
  disable_ddl_transaction!
  def up
    InTransaction.body.call(self)
  end
end

def fresh(name, *sql)
  name += Dir.glob("*.db").size.to_s unless name == "x"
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
puts "   the raise recipe is no longer in the notes; kept here as a control"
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

puts "=round3"
def migrate(a, klass, &block : Grant::Schema::Migration ->)
  InTransaction.body = ->(m : Grant::Schema::Migration) { block.call(m); nil }
  Grant::Schema::MigrationContext.for(a, klass, verbose: false).migrate
end
def again(name) # the finished file, opened by itself
  DB.connect("sqlite3:./#{name}.db") { |c| yield ->(sql : String) { r = [] of String; c.query(sql) { |x| x.each { r << Array.new(x.column_count) { x.read.to_s }.join("|") } }; r } }
end
CHECK = "PRAGMA foreign_key_check"
FAMILY = {"CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id) ON DELETE SET NULL)", "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1)"}
STEPS = ->(which : String) { ["CREATE TABLE np(id INTEGER PRIMARY KEY)", "INSERT INTO np SELECT id FROM p #{which}", "DROP TABLE p", "ALTER TABLE np RENAME TO p"] }
{"WHERE id = 2", ""}.each_with_index do |which, i|
  a = fresh("two#{i}x", *FAMILY)
  first = last = nil
  try("r1 the check first and last in one up, #{which.presence || "all copied"}") { migrate(a, InTransaction) { |m| first = rows(m.adapter, CHECK); STEPS.call(which).each { |q| m.execute q }; last = rows(m.adapter, CHECK) } }
  file = Dir.glob("two#{i}x*.db").first.rchop(".db")
  again(file) { |q| puts "      first #{first} last #{last} opened again #{q.call(CHECK)} c #{q.call("SELECT * FROM c")}" }
end
{InTransaction, Without}.each_with_index do |klass, i|
  {false, true}.each do |off|
    a = fresh("un#{i}#{off}x", *FAMILY)
    try("r1 #{klass}#{off ? ", PRAGMA foreign_keys = OFF first" : ""}") { migrate(a, klass) { |m| m.execute("PRAGMA foreign_keys = OFF") if off; STEPS.call("").each { |q| m.execute q } } }
    again(Dir.glob("un#{i}#{off}x*.db").first.rchop(".db")) { |q| puts "      c #{q.call("SELECT x IS NULL FROM c")} (1 = the reference was cleared) check #{q.call(CHECK)}" }
  end
end
{"" => "", "-- +micrate NoTransaction\n" => "", "-- +micrate NoTransaction\n " => "PRAGMA foreign_keys = OFF;\n"}.each_with_index do |(mode, first), i|
  {"WHERE id = 2", ""}.each_with_index do |which, k|
    a = fresh("sql#{i}#{k}x", *FAMILY)
    Dir.mkdir_p("m#{i}#{k}")
    File.write("m#{i}#{k}/20261223000009_rebuild.sql", "-- +micrate Up\n#{mode.strip}\n#{first}#{STEPS.call(which).map { |q| q.strip + ";\n" }.join}#{CHECK};\n")
    try("r1 SQL file #{mode.strip} #{first.strip} #{which.presence || "all copied"}") { Grant::Schema::MigrationContext.new(a, paths: ["m#{i}#{k}"], verbose: false).migrate }
    again(Dir.glob("sql#{i}#{k}x*.db").first.rchop(".db")) { |q| puts "      c cleared #{q.call("SELECT x IS NULL FROM c")} opened again #{q.call(CHECK)}" }
  end
end
{"?foreign_keys=1", ""}.each_with_index do |url, i| # what bin/micrate does: the driver, one transaction a file
  name = "mic#{i}"
  DB.connect("sqlite3:./#{name}.db") { |c| FAMILY.each { |q| c.exec q } }
  try("r1 like bin/micrate, DATABASE_URL #{url.presence || "without foreign_keys"}") { DB.connect("sqlite3:./#{name}.db#{url}") { |c| (["BEGIN", "PRAGMA defer_foreign_keys = ON"] + STEPS.call("") + ["COMMIT"]).each { |q| c.exec q } } }
  again(name) { |q| puts "      c cleared #{q.call("SELECT x IS NULL FROM c")} check #{q.call(CHECK)}" }
end
QUOTED = {"CREATE TABLE t(id INTEGER PRIMARY KEY, \"first name\" TEXT)", "CREATE UNIQUE INDEX i ON t(\"first name\")", "CREATE INDEX taken ON t(id)"}
NAMES = "SELECT name FROM sqlite_schema WHERE type = 'index'"
a = fresh("ren", *QUOTED)
s = Grant::Schema::AdapterStatements.new(a)
try("r3 rename_index, a column whose name needs quotes, no transaction") { s.rename_index(:t, "i", "j") }
puts "      #{rows(a, NAMES)}"
2.times { |k| try("r3 DROP INDEX IF EXISTS, then the old SQL with the new name (#{k + 1}. time)") { a.open(&.exec(%(DROP INDEX IF EXISTS j))); a.open(&.exec(%(CREATE UNIQUE INDEX j ON t("first name")))) } }
try("r3 a duplicate") { a.open(&.exec(%(INSERT INTO t("first name") VALUES ('a'), ('a')))) }
a = fresh("rent", *QUOTED)
try("r3 the same rename in a migration's transaction") { migrate(a, InTransaction) { |m| m.rename_index(:t, "i", "j") } }
puts "      #{rows(a, NAMES)}"
{InTransaction, Without}.each do |klass|
  a = fresh("tak", "CREATE TABLE users(id INTEGER PRIMARY KEY, email TEXT)", index % {"old_email", "users"}, "CREATE INDEX taken ON users(id)")
  try("r3 rename to a name that exists, #{klass}") { migrate(a, klass) { |m| m.rename_index(:users, "old_email", "taken") } }
  puts "      #{rows(a, NAMES)}"
end
a = fresh("trg", "CREATE TABLE posts(id INTEGER PRIMARY KEY)", "CREATE TRIGGER g AFTER INSERT ON Posts BEGIN SELECT 1; END")
puts "   #500 search: #{rows(a, triggers)} with COLLATE NOCASE: #{rows(a, "SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND tbl_name = 'posts' COLLATE NOCASE").size}"
a = fresh("chk", "CREATE TABLE t(id INTEGER PRIMARY KEY, channel TEXT)", "CREATE INDEX i ON t(channel)", "CREATE TRIGGER g AFTER INSERT ON t BEGIN SELECT 1; END")
Grant::Schema::AdapterStatements.new(a).add_check_constraint :t, "channel IN ('email', 'sms')", name: "ck"
puts "   #475 after add_check_constraint: #{rows(a, "SELECT type, name FROM sqlite_schema")}"
{"", "CREATE TRIGGER vg INSTEAD OF INSERT ON v BEGIN INSERT INTO log VALUES (new.s); END"}.each do |trigger|
  a = fresh("vw", "CREATE TABLE status(id INTEGER PRIMARY KEY, status TEXT)", "CREATE TABLE log(x)", "INSERT INTO status VALUES (1, 'open')", "CREATE VIEW v AS SELECT status AS s FROM status", trigger.presence || "SELECT 1")
  s = Grant::Schema::AdapterStatements.new(a)
  puts "   #448 #{trigger.empty? ? "a view" : "a view with a trigger"}"
  try("#448 rename_column") { s.rename_column(:status, :status, :state) }
  puts "      #{rows(a, SCHEMA)}"
  try("#448 read the changed view") { puts "      #{rows(a, "SELECT * FROM v")}" }
  try("#448 made again from the old SQL") { s.execute("DROP VIEW v"); puts "      left #{rows(a, "SELECT name FROM sqlite_schema")}"; s.execute("CREATE VIEW v AS SELECT state AS s FROM status"); s.execute(trigger) unless trigger.empty? }
  try("#448 use it") { puts "      view #{rows(a, "SELECT * FROM v")}"; unless trigger.empty?; a.open(&.exec("INSERT INTO v(s) VALUES ('new')")); puts "      log #{rows(a, "SELECT * FROM log")}"; end }
end
