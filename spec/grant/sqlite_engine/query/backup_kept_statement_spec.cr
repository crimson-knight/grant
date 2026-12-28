require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/file_check"

# Restores a database into an open connection that keeps prepared statements,
# on Grant's engine and on C SQLite.
private module KeptStatement
  alias Engine = Grant::SQLite3::Engine

  GRANT = Engine::GrantEngine.new.as(Engine)
  C     = Engine::LibSQLite3Engine.new.as(Engine)
  SHELL = "/usr/bin/sqlite3"
  # Both files get one schema cookie, as two histories of equal length do.
  SAME_COOKIE = "; PRAGMA schema_version = 77"

  def self.open(engine : Engine, path : String) : Engine::Database
    code, database = engine.open(path)
    raise "open #{path} failed (#{code}): #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  def self.with_folder(& : String ->) : Nil
    folder = File.tempname("backup-kept-statement")
    Dir.mkdir(folder)
    begin
      yield folder
    ensure
      FileUtils.rm_rf(folder)
    end
  end

  # Writes a file with C, so both sides start from the same bytes.
  def self.write(path : String, sql : String) : Nil
    database = open(C, path)
    code = database.exec(sql)
    raise "#{sql} failed (#{code}): #{database.error_message}" unless code == Engine::OK_CODE
    database.close
  end

  def self.prepare(database : Engine::Database, sql : String) : Engine::PreparedStatement
    code, statement = database.prepare(sql)
    raise "#{sql} failed (#{code}): #{database.error_message}" unless code == Engine::OK_CODE
    statement
  end

  def self.row(statement : Engine::PreparedStatement) : String
    (0...statement.column_count).join('|') { |column| statement.column_type(column).null? ? "NULL" : statement.column_text(column) }
  end

  # Runs *statement* to its end: its rows, or the error, and resets it.
  def self.run(database : Engine::Database, statement : Engine::PreparedStatement) : String
    rows = [] of String
    code = statement.step
    while code == Engine::ROW_CODE
      rows << row(statement)
      code = statement.step
    end
    outcome = code == Engine::DONE_CODE ? "#{rows.join("; ")} (#{database.changes} changed)" : "error #{code}: #{database.error_message}"
    statement.reset
    outcome
  end

  def self.run(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "error #{code}: #{database.error_message}" unless code == Engine::OK_CODE
    outcome = run(database, statement)
    statement.finalize_statement
    outcome
  end

  # Yields a way to ask C's shell, a process of its own that keeps *path* open:
  # two libraries in one process would share their file locks.
  def self.with_shell(path : String, & : (String -> String) ->) : Nil
    Process.run(SHELL, [path], input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Inherit) do |shell|
      yield ->(sql : String) do
        shell.input.puts "#{sql};\nSELECT 'end';"
        shell.input.flush
        rows = [] of String
        while (line = shell.output.gets) && line != "end"
          rows << line
        end
        rows.join("; ")
      end
      shell.input.close
    end
  end

  # Sets a header field in the file: the change counter with the place that
  # says for which counter the page count holds, or the schema cookie.
  def self.set_header(path : String, field : UInt32, *list_of_offsets : UInt8) : Nil
    File.open(path, "r+") do |file|
      list_of_offsets.each do |offset|
        file.seek(offset)
        file.write_bytes(field, IO::ByteFormat::BigEndian)
      end
    end
  end

  # What another connection does and reads after a restore while it stays open:
  # it has read and written table a before. The source's change counter is set
  # to *source_counter*, where the target's is 100 when the restore starts.
  def self.seen_by_another(engine : Engine, in_shell : Bool, mode : String, source_sql : String, source_counter : UInt32, sql : String) : Array(String)
    result = [] of String
    with_folder do |folder|
      source_path, target_path = File.join(folder, "source.db"), File.join(folder, "target.db")
      write(source_path, source_sql + SAME_COOKIE)
      write(target_path, "PRAGMA journal_mode = #{mode}; #{TWO_TABLES}#{SAME_COOKIE}")
      set_header(source_path, source_counter, 24_u8, 92_u8)
      set_header(target_path, 99_u32, 24_u8, 92_u8)
      source, target = open(engine, source_path), open(engine, target_path)
      run(target, "SELECT * FROM a")
      use = ->(ask : String -> String) do
        # The one commit that makes the target's counter 100.
        ask.call("UPDATE a SET x = 'before'")
        ask.call(sql) if sql.starts_with?("SELECT")
        result << "restore #{source.backup_to(target)}" << ask.call(sql) << ask.call("SELECT x FROM a") << ask.call("SELECT x FROM b")
      end
      if in_shell
        with_shell(target_path) { |ask| use.call(ask) }
      else
        other = open(engine, target_path)
        kept = Hash(String, Engine::PreparedStatement).new { |statements, text| statements[text] = prepare(other, text) }
        kept[sql]
        use.call(->(text : String) { run(other, kept[text]).split(" (").first })
        kept.each_value(&.finalize_statement)
        other.close
      end
      [source, target].each(&.close)
      result.concat(content(target_path))
    end
    result
  end

  CONTENT = ["PRAGMA integrity_check", "SELECT type, name FROM sqlite_schema ORDER BY name", "SELECT * FROM a", "SELECT * FROM b"]

  # What a new connection of C reads from the file.
  def self.content(path : String) : Array(String)
    database = open(C, path)
    content = CONTENT.map { |sql| run(database, sql) }
    database.close
    content
  end

  # Prepares and runs *sql* on a target made by *before*, restores a source made
  # by *source_sql* into it and runs the kept statement again. Returns the
  # code of the restore, that outcome, what the connection reads and the file.
  def self.after_restore(engine : Engine, before : String, source_sql : String, sql : String) : Array(String)
    result = [] of String
    with_folder do |folder|
      source_path, target_path = File.join(folder, "source.db"), File.join(folder, "target.db")
      write(source_path, source_sql + SAME_COOKIE)
      write(target_path, before + SAME_COOKIE)
      source, target = open(engine, source_path), open(engine, target_path)
      statement = prepare(target, sql)
      run(target, statement)
      result << "restore #{source.backup_to(target)}" << run(target, statement)
      result.concat(CONTENT.map { |query| run(target, query) })
      statement.finalize_statement
      result << run(target, "PRAGMA schema_version")
      [source, target].each(&.close)
      result.concat(content(target_path))
    end
    result
  end

  TWO_TABLES = "CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES ('old a'); INSERT INTO b VALUES ('old b')"
  SAME_ORDER = "CREATE TABLE a(x); CREATE TABLE b(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')"
  SWAPPED    = "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')"

  # The target and the source of each case.
  CASES = {
    "the tables in another order"  => {TWO_TABLES, SWAPPED},
    "the columns in another order" => {"CREATE TABLE a(x, y); CREATE TABLE b(x); INSERT INTO a VALUES ('old x', 'old y')",
                                       "CREATE TABLE a(y, x); CREATE TABLE b(x); INSERT INTO a VALUES ('new y', 'new x')"},
    "a table where an index was" => {"CREATE TABLE a(x); CREATE INDEX i ON a(x); CREATE TABLE b(x); INSERT INTO a VALUES ('old a')",
                                     "CREATE TABLE a(x); CREATE TABLE b(x); CREATE INDEX i ON b(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')"},
    "an index where the table was" => {"CREATE TABLE b(x); CREATE TABLE a(x)",
                                       "CREATE TABLE b(x); CREATE INDEX i ON b(x); CREATE TABLE a(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')"},
    "fewer pages than the table's" => {"CREATE TABLE b(x); CREATE TABLE c(x); CREATE TABLE a(x); INSERT INTO a VALUES ('old a')",
                                       "CREATE TABLE b(x); CREATE TABLE a(x); INSERT INTO a VALUES ('new a'); INSERT INTO b VALUES ('new b')"},
    "one more index"  => {TWO_TABLES, "CREATE TABLE a(x); CREATE TABLE b(x); CREATE UNIQUE INDEX i ON a(x); INSERT INTO a VALUES ('new a'), ('for a')"},
    "no such table"   => {TWO_TABLES, "CREATE TABLE b(x); CREATE TABLE c(x); INSERT INTO b VALUES ('new b')"},
    "no table"        => {TWO_TABLES, "SELECT 1"},
    "other page size" => {TWO_TABLES, "PRAGMA page_size = 1024; #{SWAPPED}"},
  }
  STATEMENTS = ["SELECT * FROM a", "SELECT x FROM a", "INSERT INTO a(x) VALUES ('for a')", "UPDATE a SET x = 'changed'", "DELETE FROM a"]
end

describe "Grant::SQLite3::Engine::Database#backup_to into a connection that keeps statements" do
  {"DELETE", "WAL"}.each do |mode|
    KeptStatement::CASES.each do |name, (before, source)|
      KeptStatement::STATEMENTS.each do |sql|
        it "runs #{sql} as C does after a restore with #{name} (#{mode})" do
          target = "PRAGMA journal_mode = #{mode}; #{before}"
          ours = KeptStatement.after_restore(KeptStatement::GRANT, target, source, sql)
          ours.should eq(KeptStatement.after_restore(KeptStatement::C, target, source, sql))
        end
      end
    end
  end

  it "reads and writes the table the statement names" do
    swapped = ->(sql : String) { KeptStatement.after_restore(KeptStatement::GRANT, KeptStatement::TWO_TABLES, KeptStatement::SWAPPED, sql) }
    swapped.call("SELECT * FROM a")[0, 2].should eq(["restore 0", "new a (0 changed)"])
    swapped.call("INSERT INTO a(x) VALUES ('for a')")[-2..].map(&.split(" (").first).should eq(["new a; for a", "new b"])
    swapped.call("DELETE FROM a")[-2..].map(&.split(" (").first).should eq(["", "new b"])
  end

  # The target counts on from its own header fields, whatever the source's are:
  # the change counter (byte 24) and the schema cookie (byte 40).
  {24_u8 => "change counter", 40_u8 => "schema cookie"}.each do |offset, field|
    {0_u32 => 1_u32, 77_u32 => 78_u32, 4294967295_u32 => 0_u32}.each do |count, next_count|
      {4096, 1024}.each do |page_size|
        it "leaves the #{field} #{next_count} where the target had #{count} (pages of #{page_size})" do
          list_of_counts = [KeptStatement::GRANT, KeptStatement::C].map do |engine|
            found = 1_u32
            KeptStatement.with_folder do |folder|
              source_path, target_path = File.join(folder, "source.db"), File.join(folder, "target.db")
              KeptStatement.write(source_path, "PRAGMA page_size = #{page_size}; #{KeptStatement::SWAPPED}")
              KeptStatement.write(target_path, KeptStatement::TWO_TABLES)
              KeptStatement.set_header(source_path, 500_u32, offset)
              KeptStatement.set_header(target_path, count, offset)
              source, target = KeptStatement.open(engine, source_path), KeptStatement.open(engine, target_path)
              source.backup_to(target).should eq(0)
              [source, target].each(&.close)
              found = File.open(target_path) { |file| file.seek(offset); file.read_bytes(UInt32, IO::ByteFormat::BigEndian) }
            end
            found
          end
          list_of_counts.should eq([next_count, next_count])
        end
      end
    end
  end

  # The copy is restored after *commits* commits, so that for one of them the
  # change counters of the copy and of the file are 1 apart or equal.
  {"DELETE", "WAL"}.each do |mode|
    (0..5).each do |commits|
      it "is seen by another connection that keeps pages, #{commits} commits after the copy was made (#{mode})" do
        outcomes = [KeptStatement::GRANT, KeptStatement::C].map do |engine|
          result = [] of String
          KeptStatement.with_folder do |folder|
            path, copy_path = File.join(folder, "app.db"), File.join(folder, "copy.db")
            KeptStatement.write(path, "PRAGMA journal_mode = #{mode}; #{KeptStatement::TWO_TABLES}; CREATE INDEX i ON a(x)")
            target, other, copy = {path, path, copy_path}.map { |name| KeptStatement.open(engine, name) }
            target.backup_to(copy).should eq(0)
            commits.times { target.exec("UPDATE a SET x = x || '!'").should eq(0) }
            KeptStatement.run(other, "SELECT * FROM a").should start_with("old a#{"!" * commits} (")
            copy.backup_to(target).should eq(0)
            result << KeptStatement.run(other, "SELECT * FROM a") << KeptStatement.run(other, "INSERT INTO a VALUES ('other')")
            [target, other, copy].each(&.close)
            result.concat(KeptStatement.content(path))
            # The restored row and the other connection's are both stored.
            SQLiteFileCheck.expect_sound(path, {"old a", "other"}, "a", "x")
          end
          result
        end
        outcomes[0].should eq(outcomes[1])
        outcomes[0][0].should start_with("old a (")
        outcomes[0][-2].should start_with("old a; other (")
      end
    end
  end

  it "starts at 1 in a target that was empty" do
    KeptStatement.after_restore(KeptStatement::GRANT, "SELECT 1", KeptStatement::SWAPPED, "SELECT 1").should eq(
      KeptStatement.after_restore(KeptStatement::C, "SELECT 1", KeptStatement::SWAPPED, "SELECT 1"))
    target = KeptStatement.open(KeptStatement::GRANT, ":memory:")
    source = KeptStatement.open(KeptStatement::GRANT, ":memory:")
    source.exec(KeptStatement::SWAPPED)
    source.backup_to(target).should eq(0)
    KeptStatement.run(target, "PRAGMA schema_version").should start_with("1 ")
    [source, target].each(&.close)
  end

  # C refuses every statement on a connection whose encoding changed until it is
  # opened again. Grant answers, with what a new connection reads.
  {"UTF-16le", "UTF-16be"}.each do |encoding|
    ["SELECT count(*) FROM a WHERE x >= 'Zoe'", "SELECT group_concat(x) FROM (SELECT x FROM a ORDER BY x)", "SELECT min(x), max(x) FROM a", "DELETE FROM a WHERE x >= 'Zoe'"].each do |sql|
      it "runs #{sql} on #{encoding} text after a restore into a UTF-8 connection" do
        KeptStatement.with_folder do |folder|
          source_path, target_path, reference_path = {"source", "target", "reference"}.map { |name| File.join(folder, "#{name}.db") }
          texts = "CREATE TABLE a(x TEXT); CREATE TABLE b(x); INSERT INTO a VALUES ('Zoe'), ('\u{141}'), ('z'), ('\u{101}'), ('\u{FFFD}'), ('\u{1F600}')"
          [source_path, reference_path].each { |path| KeptStatement.write(path, "PRAGMA encoding = '#{encoding}'; #{texts}#{KeptStatement::SAME_COOKIE}") }
          KeptStatement.write(target_path, texts + KeptStatement::SAME_COOKIE)
          source, target = KeptStatement.open(KeptStatement::GRANT, source_path), KeptStatement.open(KeptStatement::GRANT, target_path)
          statement = KeptStatement.prepare(target, sql)
          KeptStatement.run(target, statement)
          source.backup_to(target).should eq(0)
          answer = KeptStatement.run(target, statement)
          statement.finalize_statement
          [source, target].each(&.close)
          reference = KeptStatement.open(KeptStatement::GRANT, reference_path)
          KeptStatement.run(reference, sql).split(" (").first.should eq(answer.split(" (").first)
          reference.close
          KeptStatement.content(target_path).should eq(KeptStatement.content(reference_path))
        end
      end
    end
  end

  describe "while a statement of the target is open" do
    # The codes of a restore after *steps* steps of a SELECT of two rows, and of
    # one more after its reset, with the rows the SELECT gave.
    restored = ->(engine : KeptStatement::Engine, steps : UInt8, select_sql : String) do
      result = [] of String
      KeptStatement.with_folder do |folder|
        source_path, target_path = File.join(folder, "source.db"), File.join(folder, "target.db")
        KeptStatement.write(source_path, KeptStatement::SWAPPED + KeptStatement::SAME_COOKIE)
        KeptStatement.write(target_path, "#{KeptStatement::TWO_TABLES}; INSERT INTO a VALUES ('old a 2')#{KeptStatement::SAME_COOKIE}")
        source, target = KeptStatement.open(engine, source_path), KeptStatement.open(engine, target_path)
        target.exec("ATTACH ':memory:' AS other; CREATE TABLE other.o(x); INSERT INTO other.o VALUES (1), (2)")
        statement = KeptStatement.prepare(target, select_sql)
        step = -> { statement.step == KeptStatement::Engine::ROW_CODE ? KeptStatement.row(statement) : "end" }
        steps.times { result << step.call }
        code = source.backup_to(target)
        result << "restore #{code} #{target.error_message}"
        result << step.call unless code == 0
        statement.reset
        result << "restore #{source.backup_to(target)}" << KeptStatement.run(target, "SELECT * FROM a")
        statement.finalize_statement
        [source, target].each(&.close)
      end
      result
    end

    it "is refused, and the statement reads on" do
      ours = restored.call(KeptStatement::GRANT, 1_u8, "SELECT * FROM a")
      ours.should eq(["old a", "restore 1 destination database is in use", "old a 2", "restore 0", "new a (2 changed)"])
      ours.should eq(restored.call(KeptStatement::C, 1_u8, "SELECT * FROM a"))
    end

    context "at the boundary: before the first row and after the last" do
      it "restores" do
        {0_u8, 3_u8}.each do |steps|
          ours = restored.call(KeptStatement::GRANT, steps, "SELECT * FROM a")
          ours[steps].should eq("restore 0 not an error")
          ours.should eq(restored.call(KeptStatement::C, steps, "SELECT * FROM a"))
        end
      end
    end

    context "at the boundary: the statement reads only an attached database" do
      # Every statement holds main's read lock until #516 is repaired.
      pending "restores" do
        ours = restored.call(KeptStatement::GRANT, 1_u8, "SELECT * FROM other.o")
        ours[1].should eq("restore 0 not an error")
        ours.should eq(restored.call(KeptStatement::C, 1_u8, "SELECT * FROM other.o"))
      end
    end
  end

  # Copied as it was, a source's counter of 99 became the target's own 100.
  {"DELETE", "WAL"}.each do |mode|
    {"the same order" => KeptStatement::SAME_ORDER, "another order" => KeptStatement::SWAPPED}.each do |order, source|
      {98_u32, 99_u32, 100_u32}.each do |counter|
        {"SELECT x FROM a"             => {"new a", "new a", "new b"},
         "INSERT INTO a VALUES ('it')" => {"", "new a; it", "new b"},
         "UPDATE a SET x = x || '!'"   => {"", "new a!", "new b"},
         "DELETE FROM a"               => {"", "", "new b"},
        }.each do |sql, expected|
          it "lets another open connection run #{sql} on the restored file (#{mode}, tables in #{order}, source counter #{counter})" do
            by_c = KeptStatement.seen_by_another(KeptStatement::C, false, mode, source, counter, sql)
            by_c[0, 4].should eq(["restore 0", *expected])
            KeptStatement.seen_by_another(KeptStatement::GRANT, false, mode, source, counter, sql).should eq(by_c)
            KeptStatement.seen_by_another(KeptStatement::GRANT, true, mode, source, counter, sql).should eq(by_c)
          end
        end
      end
    end
  end
end
