require "spec"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"

# An UPDATE that keeps a row's key writes the new record over the old one,
# as C does (sqlite3BtreeInsert on the cursor at the row): a record of the
# old payload's size goes over the old bytes, on the page and on each
# overflow page, and a page whose bytes do not change is not written,
# journaled or counted (btreeOverwriteCell, btreeOverwriteContent). An index
# whose columns the SET list names has its entry deleted and inserted again,
# even with the same value; the other indexes are left alone
# (indexColumnIsBeingUpdated). Each case runs the same UPDATE in its own
# transaction on Grant's engine and on C SQLite, each on a copy of one
# database C built, and compares the two files byte for byte (but the
# version fields, header bytes 92 to 99), the file change counter included:
# a page written with its own bytes bumps it (#159). Both run with
# secure_delete off, upstream's default.
module OverwriteParity
  alias Engine = Grant::SQLite3::Engine

  class_getter scratch : String { File.tempname("grant_overwrite_parity").tap { |path| Dir.mkdir_p(path) } }

  # 1,024-byte pages: every tenth row of `t` holds a 3,000-byte blob kept
  # on the leaf and two overflow pages. `t` has an index on `s`, `u` has
  # none, `w` is WITHOUT ROWID.
  SETUP = "PRAGMA page_size=1024; " \
          "CREATE TABLE t(id INTEGER PRIMARY KEY, n INTEGER, s TEXT, b BLOB); " \
          "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 200) " \
          "INSERT INTO t SELECT i, i * 3, 'row' || i, CASE WHEN i % 10 = 0 THEN zeroblob(3000) ELSE x'0102' END FROM c; " \
          "CREATE INDEX t_s ON t(s); " \
          "CREATE TABLE u(id INTEGER PRIMARY KEY, n INTEGER, s TEXT); INSERT INTO u SELECT id, n, s FROM t; " \
          "CREATE TABLE w(k TEXT PRIMARY KEY, v) WITHOUT ROWID; INSERT INTO w SELECT 'k' || id, n FROM t;"

  # The database C built from SETUP, made once.
  class_getter original : Bytes do
    path = File.join(scratch, "original.db")
    File.delete?(path)
    database = open(:libsqlite3, path)
    run(database, SETUP)
    database.close
    File.open(path, "rb", &.getb_to_end)
  end

  def self.run(database : Engine::Database, sql : String) : Nil
    code = database.exec(sql)
    raise "#{sql[0, 120]}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
  end

  def self.open(engine : Symbol, path : String) : Engine::Database
    code, database = Engine.named(engine).open(path)
    raise "#{engine} open #{code}: #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  # The file *engine* leaves after *list_of_statements* run in one
  # transaction (rollback journal) on a copy of the original database, and
  # the file before that transaction. *list_of_schema_statements* run
  # first, committed on their own.
  def self.file_after(engine : Symbol, list_of_statements : Array(String),
                      list_of_schema_statements : Array(String) = [] of String) : {Bytes, Bytes}
    path = File.join(scratch, "#{engine}.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    File.write(path, original)
    database = open(engine, path)
    # secure_delete's default is a build option: the macOS library reads 2
    # and zeroes freed cell bytes, upstream 3.51.0 and Grant's engine read 0.
    run(database, "PRAGMA journal_mode=DELETE; PRAGMA secure_delete=0")
    list_of_schema_statements.each { |sql| run(database, sql) }
    before = File.open(path, "rb", &.getb_to_end)
    run(database, "BEGIN")
    list_of_statements.each { |sql| run(database, sql) }
    run(database, "COMMIT")
    database.close
    {before, File.open(path, "rb", &.getb_to_end)}
  end

  # Nil when the two files are equal but for header bytes 92 to 99;
  # otherwise the pages (1-based) that differ.
  def self.differing_pages(engine_file : Bytes, c_file : Bytes) : Array(Int32)?
    return [-1] unless engine_file.size == c_file.size
    engine_copy = engine_file.dup
    c_copy = c_file.dup
    (92..99).each { |offset| engine_copy[offset] = 0_u8; c_copy[offset] = 0_u8 }
    return if engine_copy == c_copy
    (0...c_copy.size // 1024).select { |page| engine_copy[page * 1024, 1024] != c_copy[page * 1024, 1024] }.map { |page| page + 1 }
  end

  # What the case leaves: the pages where the engine's file differs from
  # C's (nil: none) and whether C's file changed. A case that writes no
  # page leaves CLEAN, one that writes pages WRITTEN.
  def self.outcome(list_of_statements : Array(String),
                   list_of_schema_statements : Array(String) = [] of String) : {Array(Int32)?, Bool}
    c_before, c_file = file_after(:libsqlite3, list_of_statements, list_of_schema_statements)
    _engine_before, engine_file = file_after(:grant, list_of_statements, list_of_schema_statements)
    {differing_pages(engine_file, c_file), c_file != c_before}
  end

  CLEAN   = {nil, false}
  WRITTEN = {nil, true}
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#update_row" do
    it "writes no page when every column is set to the value it holds" do
      OverwriteParity.outcome(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"]).should eq(OverwriteParity::CLEAN)
    end

    it "writes no page when the SET list reads the row it writes" do
      OverwriteParity.outcome(["UPDATE t SET n = n WHERE id = 5"]).should eq(OverwriteParity::CLEAN)
      OverwriteParity.outcome(["UPDATE t SET n = n"]).should eq(OverwriteParity::CLEAN)
    end

    it "writes no page when a column no index holds keeps its value" do
      OverwriteParity.outcome(["UPDATE t SET n = 15 WHERE id = 5"]).should eq(OverwriteParity::CLEAN)
    end

    it "writes no page for a row before or after UPDATE triggers or with foreign keys on" do
      trigger = "CREATE TRIGGER u_before BEFORE UPDATE ON u BEGIN SELECT 1; END"
      OverwriteParity.outcome(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], [trigger]).should eq(OverwriteParity::CLEAN)
      trigger = "CREATE TRIGGER u_after AFTER UPDATE ON u BEGIN SELECT 1; END"
      OverwriteParity.outcome(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], [trigger]).should eq(OverwriteParity::CLEAN)
      OverwriteParity.outcome(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], ["PRAGMA foreign_keys=ON"]).should eq(OverwriteParity::CLEAN)
    end

    it "writes no leaf or overflow page of a row whose overflowing payload keeps its bytes" do
      OverwriteParity.outcome(["UPDATE t SET b = b WHERE id = 30"]).should eq(OverwriteParity::CLEAN)
      OverwriteParity.outcome(["UPDATE t SET b = zeroblob(3000) WHERE id = 30"]).should eq(OverwriteParity::CLEAN)
    end

    it "writes the one page of an overflowing payload whose bytes change there" do
      OverwriteParity.outcome(["UPDATE t SET b = zeroblob(1000) || x'07' || zeroblob(1999) WHERE id = 30"]).should eq(OverwriteParity::WRITTEN)
      OverwriteParity.outcome(["UPDATE t SET b = zeroblob(2999) || x'01' WHERE id = 30"]).should eq(OverwriteParity::WRITTEN)
      OverwriteParity.outcome(["UPDATE t SET b = x'09' || zeroblob(2999) WHERE id = 30"]).should eq(OverwriteParity::WRITTEN)
    end

    it "rewrites the entry of an index whose column the SET list names, with the same value" do
      OverwriteParity.outcome(["UPDATE t SET s = s WHERE id = 7"]).should eq(OverwriteParity::WRITTEN)
      OverwriteParity.outcome(["UPDATE t SET n = 21, s = 'row7', b = x'0102' WHERE id = 7"]).should eq(OverwriteParity::WRITTEN)
    end

    it "writes no page of a WITHOUT ROWID row whose columns keep their values" do
      OverwriteParity.outcome(["UPDATE w SET v = v WHERE k = 'k9'"]).should eq(OverwriteParity::CLEAN)
    end

    context "at the boundary of an overwrite: a record of the old payload's size" do
      it "writes the new bytes over the old ones" do
        OverwriteParity.outcome(["UPDATE u SET n = 16 WHERE id = 5"]).should eq(OverwriteParity::WRITTEN)
        OverwriteParity.outcome(["UPDATE w SET v = 28 WHERE k = 'k9'"]).should eq(OverwriteParity::WRITTEN)
      end
    end

    context "just past the boundary of an overwrite: a record one byte longer" do
      it "replaces the cell on its page" do
        differing, changed = OverwriteParity.outcome(["UPDATE u SET s = 'row05' WHERE id = 5"])
        differing.should be_nil
        changed.should_not be_false
      end
    end
  end
end

# One row in `u` (rowid 1, root page 2) and one in WITHOUT ROWID `w` (root
# page 3), in a database Grant's engine builds with 1,024-byte pages.
private def overwrite_database(name : String) : String
  path = File.join(OverwriteParity.scratch, "#{name}.db")
  {path, "#{path}-journal"}.each { |file| File.delete?(file) }
  database = Grant::SQLiteEngine::Database.open(path, read_write: true, page_size: 1024)
  database.create_table("CREATE TABLE u(id INTEGER PRIMARY KEY, s TEXT)")
  database.create_table("CREATE TABLE w(k TEXT PRIMARY KEY, v) WITHOUT ROWID")
  database.insert("u", 1_i64, [1_i64, "same"] of Grant::SQLiteEngine::Value)
  database.insert("w", nil, ["a", "same"] of Grant::SQLiteEngine::Value)
  database.close
  path
end

private def record_of(list : Array(Grant::SQLiteEngine::Value)) : Bytes
  Grant::SQLiteEngine::RecordEncoder.encode(list, Grant::SQLiteEngine::TextEncoding::UTF8)
end

private def key_order : Grant::SQLiteEngine::KeyComparator
  column = Grant::SQLiteEngine::KeyColumn.new(Grant::SQLiteEngine::Collation::Binary, false)
  Grant::SQLiteEngine::KeyComparator.new([column], Grant::SQLiteEngine::TextEncoding::UTF8)
end

# Runs *block* in a write transaction on the database at *path*; returns
# its answer and whether the file changed.
private def overwriting(path : String, & : Grant::SQLiteEngine::BTreeWriter -> Bool) : {Bool, Bool}
  before = File.open(path, "rb", &.getb_to_end)
  database = Grant::SQLiteEngine::Database.open(path, read_write: true)
  answer = false
  database.transaction { |writer| answer = yield writer.tree_writer }
  database.close
  {answer, File.open(path, "rb", &.getb_to_end) != before}
end

describe Grant::SQLiteEngine::BTreeWriter do
  describe "#table_overwrite" do
    it "leaves the file as it was when the record is the stored one" do
      path = overwrite_database("table_same")
      overwriting(path, &.table_overwrite(2_u32, 1_i64, record_of([nil, "same"] of Grant::SQLiteEngine::Value))).should eq({true, false})
    end

    context "at the boundary of an overwrite: a record of the stored size" do
      it "writes the new bytes over the old ones" do
        path = overwrite_database("table_size")
        overwriting(path, &.table_overwrite(2_u32, 1_i64, record_of([nil, "diff"] of Grant::SQLiteEngine::Value))).should eq({true, true})
      end
    end

    context "just past the boundary of an overwrite: a rowid the table lacks" do
      it "changes nothing and answers false" do
        path = overwrite_database("table_missing")
        answer, changed = overwriting(path, &.table_overwrite(2_u32, 2_i64, record_of([nil, "same"] of Grant::SQLiteEngine::Value)))
        answer.should be_false
        changed.should be_false
      end
    end
  end

  describe "#index_overwrite" do
    it "leaves the file as it was when the entry is the stored one" do
      path = overwrite_database("index_same")
      overwriting(path, &.index_overwrite(3_u32, ["a", "same"] of Grant::SQLiteEngine::Value, key_order)).should eq({true, false})
    end

    context "at the boundary of an overwrite: an entry of the stored size" do
      it "writes the new bytes over the old ones" do
        path = overwrite_database("index_size")
        overwriting(path, &.index_overwrite(3_u32, ["a", "diff"] of Grant::SQLiteEngine::Value, key_order)).should eq({true, true})
      end
    end

    context "just past the boundary of an overwrite: an entry one byte longer" do
      it "replaces the cell on its leaf" do
        path = overwrite_database("index_longer")
        overwriting(path, &.index_overwrite(3_u32, ["a", "longer"] of Grant::SQLiteEngine::Value, key_order)).should eq({true, true})
      end

      it "changes nothing and answers false for a key the table lacks" do
        path = overwrite_database("index_missing")
        answer, changed = overwriting(path, &.index_overwrite(3_u32, ["b", "same"] of Grant::SQLiteEngine::Value, key_order))
        answer.should be_false
        changed.should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#overwrite_row" do
    it "leaves the file as it was when the row is the stored one" do
      OverwriteParity.outcome(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"]).should eq(OverwriteParity::CLEAN)
    end

    context "at the boundary of an overwrite: a WITHOUT ROWID row of the stored size" do
      it "writes the new bytes over the old ones" do
        OverwriteParity.outcome(["UPDATE w SET v = 28 WHERE k = 'k9'"]).should eq(OverwriteParity::WRITTEN)
      end
    end

    context "just past the boundary of an overwrite: a WITHOUT ROWID row one byte longer" do
      it "replaces the entry as C does" do
        differing, changed = OverwriteParity.outcome(["UPDATE w SET v = 280 WHERE k = 'k9'"])
        differing.should be_nil
        changed.should_not be_false
      end
    end
  end
end
