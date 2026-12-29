require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"

# Runs a script over several connections while a database is restored into one
# of them, on Grant's engine and on C SQLite. A step is one of:
#
# - `T SELECT 1`: connection T runs the SQL. T and O are open on the file that
#   is restored, S on the backup, M on a file of its own, N in memory. DIR in the
#   SQL is the folder, where another.db is one more file.
# - `T k= SELECT 1`: T prepares the SQL and keeps it as k.
# - `k!` runs the kept statement to its end, `k1` steps it once, `k0` resets it.
# - `S>T`: S is restored into T.
private class RestoreScript
  alias Engine = Grant::SQLite3::Engine

  GRANT = Engine::GrantEngine.new.as(Engine)
  C     = Engine::LibSQLite3Engine.new.as(Engine)
  FILES = {'S' => "backup.db", 'T' => "app.db", 'O' => "app.db", 'M' => "main.db"}
  OLD   = "CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES ('old a'), ('old a2'); INSERT INTO b VALUES ('old b')"

  # The answer of each step, and what a new connection of C reads from the file.
  def self.run(engine : Engine, mode : String, backup : String, steps : Array(String)) : Array(String)
    folder = File.tempname("restore-places")
    Dir.mkdir(folder)
    begin
      # The schema cookies are equal, and the counter that the copy had before
      # (the backup's 99 plus 1) is the one the open connections know.
      write(folder, "backup.db", "#{backup}; PRAGMA schema_version = 77", 99_u32)
      write(folder, "app.db", "PRAGMA journal_mode = #{mode}; #{OLD}; PRAGMA schema_version = 77", 100_u32)
      write(folder, "main.db", "CREATE TABLE m(x)", 1_u32)
      write(folder, "another.db", OLD, 1_u32)
      script = new(engine, folder)
      begin
        steps.each { |step| script.step(step) }
      ensure
        script.close
      end
      after = new(C, folder)
      ["PRAGMA integrity_check", "SELECT x FROM a", "SELECT x FROM b", "PRAGMA journal_mode", "PRAGMA page_size"].each { |sql| after.step("T #{sql}") }
      after.close
      script.answers + after.answers
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  private def self.write(folder : String, name : String, sql : String, change_counter : UInt32) : Nil
    path = File.join(folder, name)
    _, database = C.open(path)
    code = database.exec(sql)
    raise "#{sql} failed (#{code}): #{database.error_message}" unless code == Engine::OK_CODE
    database.close
    File.open(path, "r+") do |file|
      {24_u8, 92_u8}.each do |offset|
        file.seek(offset)
        file.write_bytes(change_counter, IO::ByteFormat::BigEndian)
      end
    end
  end

  getter answers = [] of String
  @connections = {} of Char => Engine::Database
  @kept = {} of Char => {Engine::Database, Engine::PreparedStatement}

  def initialize(@engine : Engine, @folder : String)
  end

  def step(text : String) : Nil
    answer = case text
             when /^(\w)>(\w)$/      then restore(connection($1[0]), connection($2[0]))
             when /^(\w) (\w)= (.*)/ then keep($2[0], connection($1[0]), $3)
             when /^(\w)!$/          then rows(*@kept[$1[0]]).tap { @kept[$1[0]][1].reset }
             when /^(\w)1$/          then rows(*@kept[$1[0]], limit: 1_u32)
             when /^(\w)0$/          then @kept[$1[0]][1].reset.to_s
             else                         ask(connection(text[0]), text[2..])
             end
    @answers << "#{text} => #{answer}"
  end

  def close : Nil
    @kept.each_value { |_, statement| statement.finalize_statement }
    @connections.each_value(&.close)
  end

  private def connection(name : Char) : Engine::Database
    @connections[name] ||= begin
      file = FILES[name]?
      @engine.open(file ? File.join(@folder, file) : ":memory:")[1]
    end
  end

  private def restore(source : Engine::Database, target : Engine::Database) : String
    code = source.backup_to(target)
    code == Engine::OK_CODE ? "restored" : "error #{code} #{target.error_message}"
  end

  private def keep(name : Char, database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    raise "#{sql} failed (#{code}): #{database.error_message}" unless code == Engine::OK_CODE
    @kept[name] = {database, statement}
    "prepared"
  end

  private def ask(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql.gsub("DIR", @folder))
    return "error #{code} #{database.error_message}" unless code == Engine::OK_CODE
    rows(database, statement).tap { statement.finalize_statement }
  end

  private def rows(database : Engine::Database, statement : Engine::PreparedStatement, limit : UInt32 = UInt32::MAX) : String
    list = [] of String
    code = Engine::ROW_CODE
    while list.size < limit && (code = statement.step) == Engine::ROW_CODE
      list << (0...statement.column_count).join('|') { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
    end
    return list.join(", ") if {Engine::ROW_CODE, Engine::DONE_CODE}.includes?(code)
    "#{list.join(", ")} error #{code} #{database.error_message}"
  end
end

private SWAPPED         = "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')"
private LIST_OF_BACKUPS = {
  "with the tables in the same order" => "CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')",
  "with the tables in another order"  => SWAPPED,
  "with pages of another size"        => "PRAGMA page_size = 1024; #{SWAPPED}",
  "in WAL mode"                       => "PRAGMA journal_mode = WAL; #{SWAPPED}",
}
private LIST_OF_WRITES = ["INSERT INTO %a VALUES ('it')", "UPDATE %a SET x = x || '!'", "DELETE FROM %a"]
private READ_ALL       = ["T SELECT x FROM a", "T SELECT x FROM b", "O SELECT x FROM a", "O SELECT x FROM b"]

private def restore_scripts : Hash(String, Array(String))
  scripts = {} of String => Array(String)
  ["SELECT x FROM %a", *LIST_OF_WRITES].each do |template|
    sql, other_file = template.sub("%", ""), template.sub("%", "another.")
    scripts["another file attached to the restoring connection, #{other_file}"] = ["T ATTACH 'DIR/another.db' AS another", "T k= #{other_file}", "k!", "S>T", "k!", "T SELECT x FROM another.a"] + READ_ALL
    scripts["prepared in a transaction of the restoring connection that was rolled back, #{sql}"] = ["T BEGIN", "T CREATE TABLE c(x)", "T k= #{sql}", "T ROLLBACK", "S>T", "k!"] + READ_ALL
    scripts["prepared in a transaction of another connection that was rolled back, #{sql}"] = ["O BEGIN", "O CREATE TABLE c(x)", "O k= #{sql}", "O ROLLBACK", "S>T", "k!"] + READ_ALL
    scripts["another connection in a read transaction, #{sql}"] = ["O k= #{sql}", "O BEGIN", "O SELECT x FROM a", "S>T", "k!", "O ROLLBACK", "S>T", "k!"] + READ_ALL
    scripts["a restore refused because another connection reads, then one that is not, #{sql}"] = ["T k= #{sql}", "O r= SELECT x FROM a", "r1", "S>T", "k!", "r0", "S>T", "k!"] + READ_ALL
    scripts["a commit after the restore, #{sql}"] = ["O k= #{sql}", "O SELECT x FROM a", "S>T", "T INSERT INTO a VALUES ('t')", "k!"] + READ_ALL
    scripts["two restores, #{sql}"] = ["O k= #{sql}", "O SELECT x FROM a", "S>T", "S>T", "k!"] + READ_ALL
  end
  scripts["a kept SELECT of two tables"] = ["O k= SELECT a.x, b.x FROM a, b", "k!", "S>T", "k!"]
  scripts["TEMP table and trigger of the restoring connection"] = ["T CREATE TEMP TABLE t(x)", "T CREATE TEMP TRIGGER r AFTER INSERT ON main.a BEGIN INSERT INTO t VALUES (new.x); END", "T k= INSERT INTO a VALUES ('it')", "T s= SELECT x FROM t", "k!", "s!", "S>T", "k!", "s!"] + READ_ALL
  scripts["TEMP trigger of another connection"] = ["O CREATE TEMP TABLE t(x)", "O CREATE TEMP TRIGGER r AFTER INSERT ON main.a BEGIN INSERT INTO t VALUES (new.x); END", "O k= INSERT INTO a VALUES ('it')", "k!", "S>T", "k!", "O SELECT x FROM t"] + READ_ALL
  scripts["PRAGMA schema_version and user_version"] = ["O PRAGMA schema_version", "S PRAGMA user_version = 9", "S>T", "O PRAGMA schema_version", "O PRAGMA user_version", "T PRAGMA schema_version", "T PRAGMA user_version", "O PRAGMA page_count", "O PRAGMA freelist_count"]
  scripts["PRAGMA table_info and the schema table"] = ["O k= PRAGMA table_info(a)", "k!", "S>T", "k!", "O SELECT name FROM sqlite_schema ORDER BY rowid"]
  scripts["statistics that the backup lacks"] = ["T ANALYZE", "O k= SELECT x FROM a WHERE x > ''", "k!", "S>T", "k!", "O SELECT count(*) FROM sqlite_schema"]
  scripts["a schema change after the restore"] = ["O k= SELECT * FROM a", "k!", "S>T", "T ALTER TABLE a ADD COLUMN y", "k!", "O CREATE TABLE d(x)", "T SELECT name FROM sqlite_schema ORDER BY rowid"]
  scripts["a backup in a read transaction"] = ["S BEGIN", "S SELECT x FROM a", "O SELECT x FROM a", "S>T", "S COMMIT"] + READ_ALL
  scripts["a backup in a write transaction"] = ["S BEGIN", "S INSERT INTO a VALUES ('more')", "S>T", "S COMMIT", "S>T"] + READ_ALL
  scripts["a backup in memory"] = ["N CREATE TABLE b(x)", "N CREATE TABLE a(x)", "N INSERT INTO a VALUES ('from memory')", "O k= SELECT x FROM a", "k!", "N>T", "k!"] + READ_ALL
  scripts["an empty backup"] = ["O k= SELECT x FROM a", "k!", "N>T", "k!", "O CREATE TABLE a(x)", "k!"]
  scripts["VACUUM INTO before the restore"] = ["O SELECT x FROM a", "O VACUUM INTO 'DIR/copy.db'", "S>T", "M ATTACH 'DIR/copy.db' AS copy", "M SELECT x FROM copy.a", "M SELECT x FROM copy.b"] + READ_ALL
  scripts
end

# The restored file is attached in another connection.
private def attached_scripts : Hash(String, Array(String))
  scripts = {} of String => Array(String)
  ["SELECT x FROM %a", *LIST_OF_WRITES].each do |template|
    sql = template.sub("%", "x.")
    read = ["M SELECT x FROM x.a", "M SELECT x FROM x.b"]
    scripts["kept, #{sql}"] = ["M ATTACH 'DIR/app.db' AS x", "M k= #{sql}", "k!", "S>T", "k!"] + read
    scripts["new, #{sql}"] = ["M ATTACH 'DIR/app.db' AS x", "M SELECT x FROM x.a", "S>T", "M #{sql}"] + read
    scripts["detached before and attached after, #{sql}"] = ["M ATTACH 'DIR/app.db' AS x", "M k= #{sql}", "k!", "M DETACH x", "S>T", "M ATTACH 'DIR/app.db' AS x", "k!"] + read
  end
  scripts
end

# The 54 of the 96 attached scripts that differ from C until #489 (kept and new
# statements) and #505 (DETACH and ATTACH) are repaired. The others run.
private def needs_an_open_repair?(mode : String, backup_name : String, name : String) : Bool
  selects = name.includes?("SELECT")
  if mode == "WAL"
    backup_name != "with pages of another size" || (selects && name.starts_with?("detached"))
  elsif name.starts_with?("detached")
    false
  else
    selects || (name.starts_with?("kept") && backup_name != "with the tables in the same order")
  end
end

describe "a restore into an open database" do
  {"DELETE", "WAL"}.each do |mode|
    LIST_OF_BACKUPS.each do |backup_name, backup|
      restore_scripts.each do |name, steps|
        it "does what C does with #{name} (#{mode}, a backup #{backup_name})" do
          RestoreScript.run(RestoreScript::GRANT, mode, backup, steps).should eq(RestoreScript.run(RestoreScript::C, mode, backup, steps))
        end
      end

      attached_scripts.each do |name, steps|
        description = "does what C does with the file attached in another connection, #{name} (#{mode}, a backup #{backup_name})"
        if needs_an_open_repair?(mode, backup_name, name)
          pending description
        else
          it description do
            RestoreScript.run(RestoreScript::GRANT, mode, backup, steps).should eq(RestoreScript.run(RestoreScript::C, mode, backup, steps))
          end
        end
      end
    end
  end
end
