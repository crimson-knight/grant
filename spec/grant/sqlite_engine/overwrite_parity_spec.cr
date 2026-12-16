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
# a page written with its own bytes bumps it (#159).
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
    run(database, "PRAGMA journal_mode=DELETE")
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

  # Runs the case on both engines; checks the files are equal and, when
  # *clean*, that C left the file as it was (the case writes no page).
  def self.check(list_of_statements : Array(String), clean : Bool,
                 list_of_schema_statements : Array(String) = [] of String) : Nil
    c_before, c_file = file_after(:libsqlite3, list_of_statements, list_of_schema_statements)
    _engine_before, engine_file = file_after(:grant, list_of_statements, list_of_schema_statements)
    differing_pages(engine_file, c_file).should be_nil
    (c_file == c_before).should eq(clean)
  end
end

describe "An UPDATE that keeps the row's key, on Grant's engine and C SQLite" do
  it "writes no page when every column is set to the value it holds" do
    OverwriteParity.check(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], clean: true)
  end

  it "writes no page when the SET list reads the row it writes" do
    OverwriteParity.check(["UPDATE t SET n = n WHERE id = 5"], clean: true)
    OverwriteParity.check(["UPDATE t SET n = n"], clean: true)
  end

  it "writes no page when a column no index holds keeps its value" do
    OverwriteParity.check(["UPDATE t SET n = 15 WHERE id = 5"], clean: true)
  end

  it "writes no page for a row before or after UPDATE triggers or with foreign keys on" do
    trigger = "CREATE TRIGGER u_before BEFORE UPDATE ON u BEGIN SELECT 1; END"
    OverwriteParity.check(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], clean: true, list_of_schema_statements: [trigger])
    trigger = "CREATE TRIGGER u_after AFTER UPDATE ON u BEGIN SELECT 1; END"
    OverwriteParity.check(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], clean: true, list_of_schema_statements: [trigger])
    OverwriteParity.check(["UPDATE u SET n = 15, s = 'row5' WHERE id = 5"], clean: true, list_of_schema_statements: ["PRAGMA foreign_keys=ON"])
  end

  it "writes no leaf or overflow page of a row whose overflowing payload keeps its bytes" do
    OverwriteParity.check(["UPDATE t SET b = b WHERE id = 30"], clean: true)
    OverwriteParity.check(["UPDATE t SET b = zeroblob(3000) WHERE id = 30"], clean: true)
  end

  it "writes the one page of an overflowing payload whose bytes change there" do
    OverwriteParity.check(["UPDATE t SET b = zeroblob(1000) || x'07' || zeroblob(1999) WHERE id = 30"], clean: false)
    OverwriteParity.check(["UPDATE t SET b = zeroblob(2999) || x'01' WHERE id = 30"], clean: false)
    OverwriteParity.check(["UPDATE t SET b = x'09' || zeroblob(2999) WHERE id = 30"], clean: false)
  end

  it "rewrites the entry of an index whose column the SET list names, with the same value" do
    OverwriteParity.check(["UPDATE t SET s = s WHERE id = 7"], clean: false)
    OverwriteParity.check(["UPDATE t SET n = 21, s = 'row7', b = x'0102' WHERE id = 7"], clean: false)
  end

  it "writes no page of a WITHOUT ROWID row whose columns keep their values" do
    OverwriteParity.check(["UPDATE w SET v = v WHERE k = 'k9'"], clean: true)
  end

  context "at the boundary of an overwrite: a record of the old payload's size" do
    it "writes the new bytes over the old ones" do
      OverwriteParity.check(["UPDATE u SET n = 16 WHERE id = 5"], clean: false)
      OverwriteParity.check(["UPDATE w SET v = 28 WHERE k = 'k9'"], clean: false)
    end
  end

  context "just past the boundary of an overwrite: a record one byte longer" do
    it "replaces the cell on its page" do
      OverwriteParity.check(["UPDATE u SET s = 'row05' WHERE id = 5"], clean: false)
    end
  end
end
