require "spec"
require "file_utils"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

# A database with no table yet, as C SQLite 3.51.0 treats it (#227):
# PRAGMA page_size sets the size of its first page (sqlite3BtreeSetPageSize
# before BTS_PAGESIZE_FIXED), and its first CREATE TABLE or CREATE VIEW
# writes schema format 4 and the text encoding into a header that has 0
# there (sqlite3StartTable), as a file C made with only PRAGMAs has. Left
# at 0, C reads the file as format 1 and ignores DESC in its indexes, so
# an index the engine wrote in DESC order is corrupt to C. Each case runs
# on both engines and compares the header fields and what C reads back.
module EmptyFileHeader
  alias Engine = Grant::SQLite3::Engine

  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_empty_file_header").tap { |path| Dir.mkdir_p(path) } }

  # Header bytes 16-17 (page size, 1 meaning 65,536), 44-47 (schema
  # format) and 56-59 (text encoding), and the file size.
  record Header, page_size : UInt32, schema_format : UInt32, text_encoding : UInt32, file_size : Int32

  def self.header(path : String) : Header
    bytes = File.open(path, "rb", &.getb_to_end)
    raw = IO::ByteFormat::BigEndian.decode(UInt16, bytes[16, 2]).to_u32
    Header.new(raw == 1 ? 65_536_u32 : raw, IO::ByteFormat::BigEndian.decode(UInt32, bytes[44, 4]),
      IO::ByteFormat::BigEndian.decode(UInt32, bytes[56, 4]), bytes.size)
  end

  def self.path(name : String) : String
    path = File.join(scratch, "#{name}_#{Random::Secure.hex(4)}.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    path
  end

  def self.open(engine : Symbol, path : String) : Engine::Database
    code, database = Engine.named(engine).open(path)
    raise "#{engine} open #{code}: #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  def self.exec(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql[0, 80]}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end

  # The rows of *sql*, each row's columns joined by '|'.
  def self.rows(database : Engine::Database, sql : String) : Array(String)
    code, statement = database.prepare(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_rows = [] of String
    while statement.step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
    end
    statement.finalize_statement
    list_of_rows
  end

  # A new database where *engine* runs *list_of_statements*: its header,
  # and what PRAGMA page_size read at the end on that connection.
  def self.new_database(engine : Symbol, list_of_statements : Array(String)) : {Header, Array(String)}
    path = self.path("new_#{engine}")
    database = open(engine, path)
    list_of_statements.each { |sql| exec(database, sql) }
    page_size = rows(database, "PRAGMA page_size")
    database.close
    {header(path), page_size}
  end

  # A file C made with *pragmas* and no schema, then *list_of_statements*
  # run by *engine*; its header, and C's integrity_check and DESC-index
  # read of the result.
  def self.after_c_pragmas(engine : Symbol, pragmas : String, list_of_statements : Array(String)) : {Header, Array(String), Array(String)}
    path = self.path("pragmas_#{engine}")
    c = open(:libsqlite3, path)
    exec(c, pragmas)
    c.close
    database = open(engine, path)
    list_of_statements.each { |sql| exec(database, sql) }
    database.close
    c = open(:libsqlite3, path)
    has_index = !rows(c, "SELECT name FROM sqlite_schema WHERE name = 't_a'").empty?
    integrity = rows(c, "PRAGMA integrity_check")
    read = has_index ? rows(c, "SELECT a FROM t INDEXED BY t_a WHERE a > 395") : [] of String
    c.close
    {header(path), integrity, read}
  end

  # What PRAGMA page_size reads on a new database after *list_of_statements*.
  def self.page_size_read(engine : Symbol, list_of_statements : Array(String)) : Array(String)
    database = open(engine, path("read_#{engine}"))
    list_of_statements.each { |sql| exec(database, sql) }
    read = rows(database, "PRAGMA page_size")
    database.close
    read
  end

  # *sql* refused after *list_of_statements* on a new database (or, given
  # *pragmas*, on a file C made with only those PRAGMAs): the result code
  # and message, and the header left behind.
  def self.refusal(engine : Symbol, list_of_statements : Array(String), sql : String, pragmas : String? = nil) : {String, Header}
    path = self.path("refused_#{engine}")
    if pragmas
      c = open(:libsqlite3, path)
      exec(c, pragmas)
      c.close
    end
    database = open(engine, path)
    list_of_statements.each { |statement| exec(database, statement) }
    code = database.exec(sql)
    outcome = "#{code} #{database.error_message}"
    database.close
    {outcome, header(path)}
  end

  TABLE_AND_DESC_INDEX = [
    "CREATE TABLE t (a INTEGER)",
    "CREATE INDEX t_a ON t (a DESC)",
    "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 400) INSERT INTO t SELECT i FROM r",
  ]
end

Spec.after_suite { FileUtils.rm_rf(EmptyFileHeader.scratch) }

describe Grant::SQLiteEngine::Pager do
  describe "#request_page_size" do
    it "gives a new database the page size PRAGMA page_size sets, as C does" do
      list = ["PRAGMA page_size = 512", "CREATE TABLE a (x)"]
      c = EmptyFileHeader.new_database(:libsqlite3, list)
      engine = EmptyFileHeader.new_database(:grant, list)
      engine.should eq(c)
      engine[0].page_size.should eq(512_u32)
      engine[0].file_size.should eq(1024)
    end

    context "at the boundary: the smallest and largest page sizes" do
      it "takes 512 and 65,536 on both engines" do
        [512, 65_536].each do |size|
          list = ["PRAGMA page_size = #{size}", "CREATE TABLE a (x)"]
          EmptyFileHeader.new_database(:grant, list).should eq(EmptyFileHeader.new_database(:libsqlite3, list))
          EmptyFileHeader.new_database(:grant, list)[0].page_size.should eq(size.to_u32)
        end
      end
    end

    context "just past the boundary: 256, 513 and 131,072" do
      it "ignores each, keeping 4,096, on both engines" do
        [256, 513, 131_072].each do |size|
          list = ["PRAGMA page_size = #{size}", "CREATE TABLE a (x)"]
          engine = EmptyFileHeader.new_database(:grant, list)
          engine.should eq(EmptyFileHeader.new_database(:libsqlite3, list))
          engine[0].page_size.should_not eq(size.to_u32)
          engine[0].page_size.should eq(4_096_u32)
        end
      end

      it "ignores a size set after a first table was rolled back, keeping the first, as C does" do
        list = ["PRAGMA page_size = 1024", "BEGIN", "CREATE TABLE a (x)", "ROLLBACK", "PRAGMA page_size = 2048", "CREATE TABLE b (x)"]
        engine = EmptyFileHeader.new_database(:grant, list)
        engine.should eq(EmptyFileHeader.new_database(:libsqlite3, list))
        engine[0].page_size.should_not eq(2_048_u32)
        engine[1].should eq(["1024"])
      end
    end
  end

  describe "#begin_write" do
    it "writes the first page of a new database at the requested size" do
      list = ["PRAGMA page_size = 2048", "CREATE TABLE a (x)"]
      engine = EmptyFileHeader.new_database(:grant, list)
      engine.should eq(EmptyFileHeader.new_database(:libsqlite3, list))
      engine[0].file_size.should eq(4096)
    end

    context "at the boundary: the first write is rolled back" do
      it "writes the next first page at the size the rolled-back one had" do
        list = ["PRAGMA page_size = 2048", "BEGIN", "CREATE TABLE a (x)", "ROLLBACK", "CREATE TABLE b (x)"]
        engine = EmptyFileHeader.new_database(:grant, list)
        engine.should eq(EmptyFileHeader.new_database(:libsqlite3, list))
        engine[0].page_size.should eq(2_048_u32)
      end
    end

    context "just past the boundary: a new size requested after the rollback" do
      it "is refused, as C keeps BTS_PAGESIZE_FIXED" do
        list = ["PRAGMA page_size = 2048", "BEGIN", "CREATE TABLE a (x)", "ROLLBACK", "PRAGMA page_size = 512", "CREATE TABLE b (x)"]
        engine = EmptyFileHeader.new_database(:grant, list)
        engine.should eq(EmptyFileHeader.new_database(:libsqlite3, list))
        engine[0].page_size.should_not eq(512_u32)
      end
    end
  end

  describe ".cache_page_count" do
    it "turns cache_size -2000 at 4,096-byte pages into C's 483 pages" do
      Grant::SQLiteEngine::Pager.cache_page_count(-2000_i64, 4096_u32).should eq(483_i64)
    end

    context "at the boundary: the largest page size, 65,536" do
      it "gives 31 pages for -2000 KiB" do
        Grant::SQLiteEngine::Pager.cache_page_count(-2000_i64, 65_536_u32).should eq(31_i64)
      end
    end

    context "just past the boundary: a size of 0 or more" do
      it "is a page count already and is not converted" do
        Grant::SQLiteEngine::Pager.cache_page_count(0_i64, 4096_u32).should eq(0_i64)
        Grant::SQLiteEngine::Pager.cache_page_count(2000_i64, 65_536_u32).should_not eq(31_i64)
      end
    end
  end

  describe "#current_page_size" do
    it "reads back the size requested for a database with no page yet" do
      list = ["PRAGMA page_size = 1024"]
      path = EmptyFileHeader.path("read_grant")
      database = EmptyFileHeader.open(:grant, path)
      EmptyFileHeader.exec(database, list[0])
      EmptyFileHeader.rows(database, "PRAGMA page_size").should eq(["1024"])
      database.close
    end

    context "at the boundary: the first table fixes the size" do
      it "reads the file's size, on both engines" do
        list = ["PRAGMA page_size = 1024", "CREATE TABLE a (x)"]
        EmptyFileHeader.new_database(:grant, list)[1].should eq(EmptyFileHeader.new_database(:libsqlite3, list)[1])
      end
    end

    context "just past the boundary: a size set after the first table" do
      it "is ignored on both engines" do
        list = ["CREATE TABLE a (x)", "PRAGMA page_size = 1024"]
        engine = EmptyFileHeader.new_database(:grant, list)
        engine.should eq(EmptyFileHeader.new_database(:libsqlite3, list))
        engine[1].should_not eq(["1024"])
      end
    end
  end

  describe "#set_unset_schema_format" do
    it "writes format 4 and the encoding on the first table of a C file made with only PRAGMAs, so C reads the DESC index" do
      pragmas = "PRAGMA page_size = 512; PRAGMA user_version = 1"
      c = EmptyFileHeader.after_c_pragmas(:libsqlite3, pragmas, EmptyFileHeader::TABLE_AND_DESC_INDEX)
      engine = EmptyFileHeader.after_c_pragmas(:grant, pragmas, EmptyFileHeader::TABLE_AND_DESC_INDEX)
      {engine[0].schema_format, engine[0].text_encoding}.should eq({c[0].schema_format, c[0].text_encoding})
      engine[1].should eq(["ok"])
      engine[2].should eq(c[2])
      engine[2].should eq(["400", "399", "398", "397", "396"])
    end

    context "at the boundary: a view as the first schema object" do
      it "writes format 4 and the encoding on both engines" do
        list = ["CREATE VIEW v AS SELECT 1"]
        c = EmptyFileHeader.after_c_pragmas(:libsqlite3, "PRAGMA user_version = 1", list)
        engine = EmptyFileHeader.after_c_pragmas(:grant, "PRAGMA user_version = 1", list)
        {engine[0].schema_format, engine[0].text_encoding}.should eq({c[0].schema_format, c[0].text_encoding})
        engine[0].schema_format.should eq(4_u32)
      end
    end

    context "just past the boundary: a header change that creates no table or view" do
      it "leaves format and encoding at 0 on both engines" do
        list = ["PRAGMA user_version = 2"]
        c = EmptyFileHeader.after_c_pragmas(:libsqlite3, "PRAGMA user_version = 1", list)
        engine = EmptyFileHeader.after_c_pragmas(:grant, "PRAGMA user_version = 1", list)
        {engine[0].schema_format, engine[0].text_encoding}.should eq({c[0].schema_format, c[0].text_encoding})
        (engine[0].schema_format == 4_u32).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#create_table" do
    it "sets schema format 4 and the encoding on a C file made with only PRAGMAs" do
      engine = EmptyFileHeader.after_c_pragmas(:grant, "PRAGMA user_version = 1", ["CREATE TABLE t (a INTEGER)"])
      {engine[0].schema_format, engine[0].text_encoding}.should eq({4_u32, 1_u32})
    end

    context "at the boundary: a second table" do
      it "leaves the format the first one set, as C does" do
        list = ["CREATE TABLE t (a INTEGER)", "CREATE TABLE u (b)"]
        engine = EmptyFileHeader.after_c_pragmas(:grant, "PRAGMA user_version = 1", list)
        engine[0].should eq(EmptyFileHeader.after_c_pragmas(:libsqlite3, "PRAGMA user_version = 1", list)[0])
      end
    end

    context "just past the boundary: a table that already exists" do
      it "is refused with C's error, leaving C's header" do
        engine = EmptyFileHeader.refusal(:grant, ["CREATE TABLE t (a)"], "CREATE TABLE t (a)")
        engine.should eq(EmptyFileHeader.refusal(:libsqlite3, ["CREATE TABLE t (a)"], "CREATE TABLE t (a)"))
        engine[0].should eq("1 table t already exists")
      end

      it "leaves format 0 when the first CREATE TABLE on a PRAGMA-only C file is refused" do
        arguments = {[] of String, "CREATE TABLE sqlite_t (a)", "PRAGMA user_version = 1"}
        engine = EmptyFileHeader.refusal(:grant, *arguments)
        engine.should eq(EmptyFileHeader.refusal(:libsqlite3, *arguments))
        engine[0].should eq("1 object name reserved for internal use: sqlite_t")
        engine[1].schema_format.should_not eq(4_u32)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe "#run" do
    it "sets and reads the page size of a database with no page yet, as C does" do
      list = ["PRAGMA page_size = 2048"]
      EmptyFileHeader.page_size_read(:grant, list).should eq(EmptyFileHeader.page_size_read(:libsqlite3, list))
    end

    context "at the boundary: 65,536" do
      it "reads back 65536" do
        EmptyFileHeader.page_size_read(:grant, ["PRAGMA page_size = 65536"]).should eq(["65536"])
      end

      it "takes 1024.0 and 0x400 as 1,024, reading C's leading digits" do
        ["PRAGMA page_size = 1024.0", "PRAGMA page_size = 0x400"].each do |sql|
          engine = EmptyFileHeader.page_size_read(:grant, [sql])
          engine.should eq(EmptyFileHeader.page_size_read(:libsqlite3, [sql]))
          engine.should eq(["1024"])
        end
      end
    end

    context "just past the boundary: a value that is no number" do
      it "is ignored, keeping 4096, on both engines" do
        list = ["PRAGMA page_size = 'big'"]
        engine = EmptyFileHeader.page_size_read(:grant, list)
        engine.should eq(EmptyFileHeader.page_size_read(:libsqlite3, list))
        engine.should_not eq(["0"])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::SchemaPlan do
  describe "#run" do
    it "sets the format on CREATE VIEW as the first object, as C does" do
      list = ["CREATE VIEW v AS SELECT 1"]
      engine = EmptyFileHeader.after_c_pragmas(:grant, "PRAGMA user_version = 1", list)
      engine[0].should eq(EmptyFileHeader.after_c_pragmas(:libsqlite3, "PRAGMA user_version = 1", list)[0])
    end

    context "at the boundary: CREATE VIEW IF NOT EXISTS of a new view" do
      it "sets the format" do
        engine = EmptyFileHeader.after_c_pragmas(:grant, "PRAGMA user_version = 1", ["CREATE VIEW IF NOT EXISTS v AS SELECT 1"])
        engine[0].schema_format.should eq(4_u32)
      end
    end

    context "just past the boundary: CREATE VIEW of a name already taken" do
      it "is refused with C's error, leaving C's header" do
        engine = EmptyFileHeader.refusal(:grant, ["CREATE VIEW v AS SELECT 1"], "CREATE VIEW v AS SELECT 2")
        engine.should eq(EmptyFileHeader.refusal(:libsqlite3, ["CREATE VIEW v AS SELECT 1"], "CREATE VIEW v AS SELECT 2"))
        engine[0].should eq("1 view v already exists")
        engine[0].should_not start_with("0 ")
      end
    end
  end
end
