require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/file_check"

# The settings a new connection starts with on Grant's engine: upstream C
# SQLite 3.51.0's defaults on every platform, macOS included (#270). Each
# example states the values the pinned 3.51.0 build answers, so it holds on
# any machine, and compares with that build too when it is linked.
private module ConnectionDefaults
  alias Engine = Grant::SQLite3::Engine

  # "sql => answer" for one statement: the first column of each row it
  # returns, joined by commas, or the failing result code.
  def self.line(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{sql} => prepare #{code}" unless code == Engine::OK_CODE
    list_of_values = [] of String
    step = statement.step
    while step == Engine::ROW_CODE
      list_of_values << statement.column_text(0)
      step = statement.step
    end
    statement.finalize_statement
    step == Engine::DONE_CODE ? "#{sql} => #{list_of_values.join(",")}" : "#{sql} => step #{step}"
  end

  def self.open(engine : Engine, path : String) : Engine::Database
    code, database = engine.open(path)
    raise "open #{path} failed (#{code})" unless code == Engine::OK_CODE
    database
  end

  # The lines of *list_of_statements* in one new connection to a new file.
  def self.lines(engine : Engine, list_of_statements : Array(String)) : Array(String)
    in_new_directory do |directory|
      database = open(engine, File.join(directory, "defaults.db"))
      begin
        list_of_statements.map { |sql| line(database, sql) }
      ensure
        database.close
      end
    end
  end

  # A first connection runs *list_of_settings*, then a second connection to
  # the same file opens while the first is still open; both run
  # *list_of_reads*. The first connection's lines come first.
  def self.two_connection_lines(engine : Engine, list_of_settings : Array(String), list_of_reads : Array(String)) : Array(String)
    in_new_directory do |directory|
      path = File.join(directory, "shared.db")
      first = open(engine, path)
      begin
        line(first, "CREATE TABLE t(a)")
        line(first, "CREATE INDEX i ON t(a)")
        line(first, "INSERT INTO t VALUES (1)")
        list_of_settings.each { |sql| line(first, sql) }
        second = open(engine, path)
        lines = begin
          list_of_reads.map { |sql| "first: #{line(first, sql)}" } + list_of_reads.map { |sql| "second: #{line(second, sql)}" }
        ensure
          second.close
        end
      ensure
        first.close
      end
      SQLiteFileCheck.expect_sound(path, {1})
      lines
    end
  end

  def self.in_new_directory(& : String -> Array(String)) : Array(String)
    directory = File.tempname("connection-defaults")
    Dir.mkdir_p(directory)
    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # The engine's lines for *list_of_statements*, checked against the pinned
  # C 3.51.0 build when it is the linked libsqlite3.
  def self.engine_lines(list_of_statements : Array(String)) : Array(String)
    engine_lines = lines(Engine::GrantEngine.new, list_of_statements)
    if SQLiteEngineReferenceLibrary.linked?
      engine_lines.should eq(lines(Engine::LibSQLite3Engine.new, list_of_statements))
    end
    engine_lines
  end

  def self.engine_two_connection_lines(list_of_settings : Array(String), list_of_reads : Array(String)) : Array(String)
    engine_lines = two_connection_lines(Engine::GrantEngine.new, list_of_settings, list_of_reads)
    if SQLiteEngineReferenceLibrary.linked?
      engine_lines.should eq(two_connection_lines(Engine::LibSQLite3Engine.new, list_of_settings, list_of_reads))
    end
    engine_lines
  end

  def self.page_size_statements(page_size : Int32) : Array(String)
    ["PRAGMA page_size=#{page_size}", "CREATE TABLE t (x)", "PRAGMA page_size", "PRAGMA cache_spill", "PRAGMA cache_size"]
  end

  # What C 3.51.0 answers to `page_size_statements(requested)` when the
  # file takes *page_size* and the default cache holds *pages* pages.
  def self.page_size_lines(requested : Int32, page_size : Int32, pages : String) : Array(String)
    ["PRAGMA page_size=#{requested} => ", "CREATE TABLE t (x) => ", "PRAGMA page_size => #{page_size}",
     "PRAGMA cache_spill => #{pages}", "PRAGMA cache_size => -2000"]
  end

  READS = ["PRAGMA cache_size", "PRAGMA cache_spill", "PRAGMA secure_delete", "PRAGMA checkpoint_fullfsync", "PRAGMA fullfsync"]

  # What C 3.51.0 reads for READS on a new connection.
  DEFAULT_LINES = [
    "PRAGMA cache_size => -2000", "PRAGMA cache_spill => 483", "PRAGMA secure_delete => 0",
    "PRAGMA checkpoint_fullfsync => 0", "PRAGMA fullfsync => 0",
  ]
end

describe "Grant::SQLiteEngine a new connection's defaults" do
  # Every example below states C 3.51.0's answers and, with the pinned build
  # linked, also compares with it; this one says when that comparison is off.
  it "compares every example with the pinned C 3.51.0 build" do
    pending!(SQLiteEngineReferenceLibrary.pending_reason("Comparing each example with C")) unless SQLiteEngineReferenceLibrary.linked?
    SQLiteEngineReferenceLibrary.source_id.should eq(SQLiteEngineReferenceLibrary::SOURCE_ID)
  end

  it "reads upstream C 3.51.0's defaults on every platform" do
    ConnectionDefaults.engine_lines(ConnectionDefaults::READS).should eq(ConnectionDefaults::DEFAULT_LINES)
  end

  it "keeps them once the file has a table" do
    lines = ConnectionDefaults.engine_lines(["CREATE TABLE t (x)"] + ConnectionDefaults::READS)
    lines.should eq(["CREATE TABLE t (x) => "] + ConnectionDefaults::DEFAULT_LINES)
  end

  it "starts a second connection at the defaults while the first keeps its own settings" do
    settings = ["PRAGMA cache_size=100", "PRAGMA cache_spill=50", "PRAGMA secure_delete=1",
                "PRAGMA checkpoint_fullfsync=1", "PRAGMA fullfsync=1"]
    lines = ConnectionDefaults.engine_two_connection_lines(settings, ConnectionDefaults::READS)
    lines.should eq([
      "first: PRAGMA cache_size => 100", "first: PRAGMA cache_spill => 100", "first: PRAGMA secure_delete => 1",
      "first: PRAGMA checkpoint_fullfsync => 1", "first: PRAGMA fullfsync => 1",
    ] + ConnectionDefaults::DEFAULT_LINES.map { |line| "second: #{line}" })
  end

  describe "PRAGMA cache_size" do
    it "takes the smallest 32-bit value, -2147483648 (KiB), as C does" do
      lines = ConnectionDefaults.engine_lines(["PRAGMA cache_size=-2147483648", "PRAGMA cache_size", "PRAGMA cache_spill"])
      lines.should eq(["PRAGMA cache_size=-2147483648 => ", "PRAGMA cache_size => -2147483648", "PRAGMA cache_spill => 519617971"])
    end

    it "takes the largest 32-bit value, 2147483647 (pages), as C does" do
      lines = ConnectionDefaults.engine_lines(["PRAGMA cache_size=2147483647", "PRAGMA cache_size", "PRAGMA cache_spill"])
      lines.should eq(["PRAGMA cache_size=2147483647 => ", "PRAGMA cache_size => 2147483647", "PRAGMA cache_spill => 2147483647"])
    end

    context "just past the boundary" do
      it "reads -2147483649 as 0, as C's sqlite3Atoi does" do
        lines = ConnectionDefaults.engine_lines(["PRAGMA cache_size=-2147483649", "PRAGMA cache_size", "PRAGMA cache_spill"])
        lines.should eq(["PRAGMA cache_size=-2147483649 => ", "PRAGMA cache_size => 0", "PRAGMA cache_spill => 1"])
      end

      it "reads 2147483648 as 0, as C's sqlite3Atoi does" do
        lines = ConnectionDefaults.engine_lines(["PRAGMA cache_size=2147483648", "PRAGMA cache_size", "PRAGMA cache_spill"])
        lines.should eq(["PRAGMA cache_size=2147483648 => ", "PRAGMA cache_size => 0", "PRAGMA cache_spill => 1"])
      end

      it "reads only the leading integer of the text, as C's sqlite3Atoi does" do
        list_of_statements = ["PRAGMA cache_size=on", "PRAGMA cache_size", "PRAGMA cache_size=1.5", "PRAGMA cache_size",
                              "PRAGMA cache_size=0x10", "PRAGMA cache_size", "PRAGMA cache_size='abc'", "PRAGMA cache_size"]
        ConnectionDefaults.engine_lines(list_of_statements).should eq([
          "PRAGMA cache_size=on => ", "PRAGMA cache_size => 0", "PRAGMA cache_size=1.5 => ", "PRAGMA cache_size => 1",
          "PRAGMA cache_size=0x10 => ", "PRAGMA cache_size => 16", "PRAGMA cache_size='abc' => ", "PRAGMA cache_size => 0",
        ])
      end
    end
  end

  describe "PRAGMA cache_spill" do
    it "takes the smallest 32-bit value, -2147483648 (KiB), as C does" do
      lines = ConnectionDefaults.engine_lines(["PRAGMA cache_spill=-2147483648", "PRAGMA cache_spill", "PRAGMA cache_size"])
      lines.should eq(["PRAGMA cache_spill=-2147483648 => ", "PRAGMA cache_spill => 519617971", "PRAGMA cache_size => -2000"])
    end

    it "takes the largest 32-bit value, 2147483647 (pages), as C does" do
      lines = ConnectionDefaults.engine_lines(["PRAGMA cache_spill=2147483647", "PRAGMA cache_spill", "PRAGMA cache_size"])
      lines.should eq(["PRAGMA cache_spill=2147483647 => ", "PRAGMA cache_spill => 2147483647", "PRAGMA cache_size => -2000"])
    end

    context "just past the boundary" do
      it "keeps the default size and spills on for -2147483649, as C does" do
        lines = ConnectionDefaults.engine_lines(["PRAGMA cache_spill=-2147483649", "PRAGMA cache_spill"])
        lines.should eq(["PRAGMA cache_spill=-2147483649 => ", "PRAGMA cache_spill => 483"])
      end

      it "turns spills off for 2147483648, which C reads as the boolean 0" do
        lines = ConnectionDefaults.engine_lines(["PRAGMA cache_spill=2147483648", "PRAGMA cache_spill"])
        lines.should eq(["PRAGMA cache_spill=2147483648 => ", "PRAGMA cache_spill => 0"])
      end
    end
  end

  describe "PRAGMA page_size of a new file" do
    it "reads the default page cache in pages of the smallest page size, 512, and the largest, 65536, as C does" do
      {512 => "3160", 65536 => "31"}.each do |page_size, pages|
        lines = ConnectionDefaults.engine_lines(ConnectionDefaults.page_size_statements(page_size))
        lines.should eq(ConnectionDefaults.page_size_lines(page_size, page_size, pages))
      end
    end

    context "just past the boundary" do
      it "keeps 4096 and its default page cache for 256, 511 and 131072, which C ignores" do
        {256, 511, 131072}.each do |page_size|
          lines = ConnectionDefaults.engine_lines(ConnectionDefaults.page_size_statements(page_size))
          lines[2].should_not eq("PRAGMA page_size => #{page_size}")
          lines.should eq(ConnectionDefaults.page_size_lines(page_size, 4096, "483"))
        end
      end
    end
  end

  describe "PRAGMA secure_delete" do
    it "takes 0, the smallest mode, and FAST, the largest, as C does" do
      lines = ConnectionDefaults.engine_lines(["PRAGMA secure_delete=0", "PRAGMA secure_delete", "PRAGMA secure_delete=fast", "PRAGMA secure_delete"])
      lines.should eq(["PRAGMA secure_delete=0 => 0", "PRAGMA secure_delete => 0", "PRAGMA secure_delete=fast => 2", "PRAGMA secure_delete => 2"])
    end

    context "just past the boundary" do
      it "reads -1 as off and 3 as on, as C does" do
        lines = ConnectionDefaults.engine_lines(["PRAGMA secure_delete=-1", "PRAGMA secure_delete=3", "PRAGMA secure_delete"])
        lines.should eq(["PRAGMA secure_delete=-1 => 0", "PRAGMA secure_delete=3 => 1", "PRAGMA secure_delete => 1"])
      end
    end
  end

  describe "PRAGMA checkpoint_fullfsync" do
    it "takes 0 and 1, as C does" do
      lines = ConnectionDefaults.engine_lines(["PRAGMA checkpoint_fullfsync=1", "PRAGMA checkpoint_fullfsync", "PRAGMA checkpoint_fullfsync=0", "PRAGMA checkpoint_fullfsync"])
      lines.should eq(["PRAGMA checkpoint_fullfsync=1 => ", "PRAGMA checkpoint_fullfsync => 1", "PRAGMA checkpoint_fullfsync=0 => ", "PRAGMA checkpoint_fullfsync => 0"])
    end

    context "just past the boundary" do
      it "reads 2 as on and -1 as off, as C does" do
        lines = ConnectionDefaults.engine_lines(["PRAGMA checkpoint_fullfsync=2", "PRAGMA checkpoint_fullfsync", "PRAGMA checkpoint_fullfsync=-1", "PRAGMA checkpoint_fullfsync"])
        lines.should eq(["PRAGMA checkpoint_fullfsync=2 => ", "PRAGMA checkpoint_fullfsync => 1", "PRAGMA checkpoint_fullfsync=-1 => ", "PRAGMA checkpoint_fullfsync => 0"])
      end
    end
  end
end
