require "spec"
require "../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "file_utils"
require "../../support/sqlite_engine/reference_library"
require "../../support/sqlite_engine/counting_file_system"

# An UPDATE that keeps a row's key writes the new record over the old one,
# as C does (sqlite3BtreeInsert on the cursor at the row): a record of the
# old payload's size goes over the old bytes, on the page and on each
# overflow page, and a page whose bytes do not change is not written,
# journaled or counted (btreeOverwriteCell, btreeOverwriteContent). An index
# whose columns the SET list names has its entry deleted and inserted again,
# even with the same value; the other indexes are left alone
# (indexColumnIsBeingUpdated). Each case runs the same UPDATE in its own
# transaction on Grant's engine and on C SQLite, each on a copy of one
# database C built, and compares the two files byte for byte (masking
# header bytes 92 to 99 only on other builds), the file change counter included,
# and the pages each one wrote: C's are the pages its kept (PERSIST)
# journal holds and the pages it added past the old end; the engine's are
# its writes to the database file, recorded by a file system in memory. A
# page written with its own bytes shows in that list though the file looks
# the same (#159). Both run with secure_delete off, upstream's default.
module OverwriteParity
  alias Engine = Grant::SQLite3::Engine

  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_overwrite_parity").tap { |path| Dir.mkdir_p(path) } }

  PAGE_SIZE    =   1024_u32
  LARGEST_PAGE = 65_536_u32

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

  # The largest page SQLite allows, 65,536 bytes, where the offsets and
  # sizes overwrite_payload narrows to UInt16 come nearest their ceiling:
  # row 10 of `t` holds a 200,000-byte blob (8,199 bytes on the leaf, the
  # rest on overflow pages of 65,532 bytes each), row 11 a 65,490-byte blob
  # kept whole on its leaf, so its last byte sits at the page's last offsets.
  LARGEST_PAGE_SETUP = "PRAGMA page_size=65536; " \
                       "CREATE TABLE t(id INTEGER PRIMARY KEY, n INTEGER, b BLOB); " \
                       "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 20) " \
                       "INSERT INTO t SELECT i, i, CASE i WHEN 10 THEN zeroblob(200000) WHEN 11 THEN zeroblob(65490) ELSE x'0102' END FROM c; " \
                       "CREATE TABLE w(k TEXT PRIMARY KEY, v) WITHOUT ROWID; INSERT INTO w SELECT 'k' || id, n FROM t;"

  # The database C built from the setup for *page_size*, made once per size.
  @@list_of_originals = {} of UInt32 => Bytes

  def self.original(page_size : UInt32 = PAGE_SIZE) : Bytes
    @@list_of_originals[page_size] ||= begin
      path = File.join(scratch, "original-#{page_size}.db")
      File.delete?(path)
      database = open(:libsqlite3, path)
      run(database, page_size == LARGEST_PAGE ? LARGEST_PAGE_SETUP : SETUP)
      database.close
      File.open(path, "rb", &.getb_to_end)
    end
  end

  # `u` as C leaves it with an index of *stored_sql*, whose text in the
  # schema then reads *read_sql*, of the same length: every entry's
  # expression holds a value the expression no longer gives.
  def self.with_index_of_another_expression(stored_sql : String, read_sql : String) : Bytes
    pending!(SQLiteEngineReferenceLibrary.pending_reason("index entries of another expression value")) unless SQLiteEngineReferenceLibrary.linked?
    raise ArgumentError.new("#{read_sql} and #{stored_sql} have different lengths") unless stored_sql.bytesize == read_sql.bytesize
    path = File.join(scratch, "another-expression.db")
    File.write(path, original)
    database = open(:libsqlite3, path)
    run(database, stored_sql)
    database.close
    file = File.open(path, "rb", &.getb_to_end)
    size = stored_sql.bytesize
    offset = (0..PAGE_SIZE.to_i32 - size).find { |start| file[start, size] == stored_sql.to_slice } || raise "#{stored_sql} is not on page 1"
    file[offset, size].copy_from(read_sql.to_slice)
    file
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

  # What C does with *list_of_statements* in one transaction on a copy of
  # the original database: the file before that transaction, the file
  # after it, and the pages it wrote (in its kept journal, or past the old
  # end of the file). *list_of_schema_statements* run first, on their own.
  def self.c_run(list_of_statements : Array(String),
                 list_of_schema_statements : Array(String) = [] of String,
                 page_size : UInt32 = PAGE_SIZE, original : Bytes = original(page_size)) : {Bytes, Bytes, Set(UInt32)}
    path = File.join(scratch, "c.db")
    {path, "#{path}-journal"}.each { |file| File.delete?(file) }
    File.write(path, original)
    database = open(:libsqlite3, path)
    # secure_delete's default is a build option: the macOS library reads 2
    # and zeroes freed cell bytes, upstream 3.55.0 and Grant's engine read 0.
    run(database, "PRAGMA secure_delete=0")
    list_of_schema_statements.each { |sql| run(database, sql) }
    before = File.open(path, "rb", &.getb_to_end)
    File.delete?("#{path}-journal")
    # The macOS library caps a kept journal at 32,768 bytes, less than one
    # record of a 65,536-byte page; no limit keeps every record.
    run(database, "PRAGMA journal_size_limit=-1; PRAGMA journal_mode=PERSIST")
    run(database, "BEGIN")
    list_of_statements.each { |sql| run(database, sql) }
    run(database, "COMMIT")
    database.close
    after = File.open(path, "rb", &.getb_to_end)
    journal = File.exists?("#{path}-journal") ? File.open("#{path}-journal", "rb", &.getb_to_end) : Bytes.empty
    {before, after, journaled_pages(journal, page_size) + added_pages(before, after, page_size)}
  end

  # The page numbers of a kept journal's records: one header sector (512
  # bytes, the macOS sector size), then records of a page number, the page
  # and a checksum. PERSIST zeroes only the header, so the records stay.
  def self.journaled_pages(journal : Bytes, page_size : UInt32) : Set(UInt32)
    pages = Set(UInt32).new
    offset = 512_u32
    while offset + page_size + 8 <= journal.size
      page_number = IO::ByteFormat::BigEndian.decode(UInt32, journal[offset, 4])
      pages << page_number unless page_number == 0
      offset += page_size + 8
    end
    pages
  end

  # The pages past the end of *before* that *after* holds.
  def self.added_pages(before : Bytes, after : Bytes, page_size : UInt32) : Set(UInt32)
    ((before.size.to_u32 // page_size + 1)..(after.size.to_u32 // page_size)).to_set
  end

  # What Grant's engine does with the same statements, on a file system in
  # memory that records its writes: the file after the transaction and the
  # pages it wrote to the database file.
  def self.engine_run(list_of_statements : Array(String),
                      list_of_schema_statements : Array(String) = [] of String,
                      page_size : UInt32 = PAGE_SIZE, original : Bytes = original(page_size)) : {Bytes, Set(UInt32)}
    file_system = SQLiteEngineCountingFileSystem.new
    file_system.open("engine.db").write_at(0_i64, original)
    database = Grant::SQLiteEngine::Database.open("engine.db", read_write: true, file_system: file_system)
    session = Grant::SQLiteEngine::Query::Session.new(database)
    list_of_schema_statements.each { |sql| step(session, sql) }
    file_system.list_of_database_write_offsets.clear
    step(session, "BEGIN")
    list_of_statements.each { |sql| step(session, sql) }
    step(session, "COMMIT")
    pages = file_system.list_of_database_write_offsets.map { |offset| (offset // page_size + 1).to_u32 }.to_set
    database.close
    file = file_system.open("engine.db")
    bytes = Bytes.new(file.size)
    file.read_at(0_i64, bytes)
    {bytes, pages}
  end

  def self.step(session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # Returns the differing pages (1-based) or nil for equal files.
  # Include the writer fields when linked to the pinned C build.
  def self.differing_pages(engine_file : Bytes, c_file : Bytes, page_size : UInt32) : Array(Int32)?
    return [-1] unless engine_file.size == c_file.size
    engine_copy = engine_file.dup
    c_copy = c_file.dup
    unless SQLiteEngineReferenceLibrary.linked?
      (92..99).each do |offset|
        engine_copy[offset] = 0_u8
        c_copy[offset] = 0_u8
      end
    end
    return if engine_copy == c_copy
    size = page_size.to_i32
    (0...c_copy.size // size).select { |page| engine_copy[page * size, size] != c_copy[page * size, size] }.map { |page| page + 1 }
  end

  # What the case leaves: the pages where the engine's file differs from
  # C's (nil: none), whether C's file changed, and the pages the engine
  # wrote that C did not, or C wrote that the engine did not (empty: the
  # same pages). A case that writes no page leaves CLEAN, one that writes
  # pages WRITTEN.
  def self.outcome(list_of_statements : Array(String),
                   list_of_schema_statements : Array(String) = [] of String,
                   page_size : UInt32 = PAGE_SIZE, original : Bytes = original(page_size)) : {Array(Int32)?, Bool, Set(UInt32)}
    c_before, c_file, c_pages = c_run(list_of_statements, list_of_schema_statements, page_size, original)
    engine_file, engine_pages = engine_run(list_of_statements, list_of_schema_statements, page_size, original)
    {differing_pages(engine_file, c_file, page_size), c_file != c_before, (c_pages ^ engine_pages)}
  end

  NO_PAGES = Set(UInt32).new
  CLEAN    = {nil, false, NO_PAGES}
  WRITTEN  = {nil, true, NO_PAGES}
end

# The scratch folder goes once every example has run.
Spec.after_suite { FileUtils.rm_rf(OverwriteParity.scratch) }

describe Grant::SQLiteEngine::Database do
  describe "#remove_index_entries" do
    it "finds an entry whose expression gave another value by its other fields" do
      original = OverwriteParity.with_index_of_another_expression("CREATE INDEX expr ON u(lower(s), n )", "CREATE INDEX expr ON u(upper(s), n )")
      OverwriteParity.outcome(["DELETE FROM u WHERE id = 7"], original: original).should eq(OverwriteParity::WRITTEN)
    end

    ["DELETE FROM u", "UPDATE u SET s = s WHERE id = 7", "UPDATE u SET s = 'other', n = 1 WHERE id = 200",
     "REPLACE INTO u VALUES (7, 21, 'again')"].each do |sql|
      it "finds such entries for #{sql}" do
        original = OverwriteParity.with_index_of_another_expression("CREATE INDEX expr ON u(lower(s), n )", "CREATE INDEX expr ON u(upper(s), n )")
        OverwriteParity.outcome([sql], original: original).should eq(OverwriteParity::WRITTEN)
      end
    end

    context "at the boundary: every field but the rowid is computed" do
      it "finds the entry by the rowid" do
        original = OverwriteParity.with_index_of_another_expression("CREATE INDEX expr ON u(lower(s))", "CREATE INDEX expr ON u(upper(s))")
        OverwriteParity.outcome(["DELETE FROM u WHERE id = 7"], original: original).should eq(OverwriteParity::WRITTEN)
      end
    end

    context "just past the boundary: a field that is no expression differs too" do
      it "is a damaged index to both" do
        original = OverwriteParity.with_index_of_another_expression("CREATE INDEX expr ON u(lower(s), n )", "CREATE INDEX expr ON u(upper(s), id)")
        expect_raises(Grant::SQLiteEngine::SQLError, "index expr has no entry for a row of u") do
          OverwriteParity.engine_run(["DELETE FROM u WHERE id = 7"], original: original)
        end
        expect_raises(Exception, "DELETE FROM u WHERE id = 7: 11 database disk image is malformed") do
          OverwriteParity.c_run(["DELETE FROM u WHERE id = 7"], original: original)
        end
      end
    end
  end

  describe "#remove_row" do
    it "removes a row and its index entry" do
      OverwriteParity.outcome(["DELETE FROM t WHERE id = 7"]).should eq(OverwriteParity::WRITTEN)
    end

    context "at the boundary: a row of a WITHOUT ROWID table, which has its primary key for a rowid" do
      it "removes the row and its index entry" do
        OverwriteParity.outcome(["DELETE FROM w WHERE k = 'k7'"], ["CREATE INDEX w_v ON w(v)"]).should eq(OverwriteParity::WRITTEN)
      end
    end

    context "just past the boundary: an index without an entry for the row" do
      it "raises" do
        original = OverwriteParity.with_index_of_another_expression("CREATE INDEX plain ON u(n )", "CREATE INDEX plain ON u(id)")
        expect_raises(Grant::SQLiteEngine::SQLError, "index plain has no entry for a row of u") do
          OverwriteParity.engine_run(["DELETE FROM u WHERE id = 7"], original: original)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#update_row" do
    if SQLiteEngineReferenceLibrary.linked?
      it "rewrites the table and its index when every row gets the same fields" do
        OverwriteParity.outcome(["UPDATE t SET n = 15, s = 'row5', b = x'0102'"]).should eq(OverwriteParity::WRITTEN)
      end

      it "deletes and reinserts the row when the SET list assigns the same rowid" do
        OverwriteParity.outcome(["UPDATE t SET id = 5, n = 15, s = 'row5', b = x'0102' WHERE id = 5"]).should eq(OverwriteParity::WRITTEN)
      end

      it "allocates the new overflow chain before freeing the old one" do
        OverwriteParity.outcome(["UPDATE t SET b = zeroblob(2000) WHERE id = 30"]).should eq(OverwriteParity::WRITTEN)
      end

      it "rewrites an unchanged entry of a partial index when SET names a column its WHERE reads" do
        OverwriteParity.outcome(["UPDATE u SET s = s WHERE id = 7"], ["CREATE INDEX part ON u(n) WHERE s IS NOT NULL"]).should eq(OverwriteParity::WRITTEN)
      end

      context "with an index on a value SQL computes" do
        generated = ["CREATE TABLE g(id INTEGER PRIMARY KEY, s TEXT, v TEXT AS (lower(s)) VIRTUAL, k TEXT AS (lower(s)) STORED)",
                     "INSERT INTO g(id, s) SELECT id, s FROM t ORDER BY id"]

        { {"UPDATE u SET s = s WHERE id = 7", ["CREATE INDEX expr ON u(lower(s))"]},
         {"UPDATE u SET s = s, n = n WHERE id = 7", ["CREATE INDEX expr ON u(lower(s)) WHERE n > 0"]},
         {"UPDATE t SET b = b WHERE id = 30", ["DROP INDEX t_s", "CREATE INDEX long ON t(hex(b))"]},
         {"UPDATE g SET s = s WHERE id = 7", generated + ["CREATE INDEX gv ON g(v)"]},
        }.each do |sql, schema|
          it "leaves an entry with the same bytes alone: #{sql} with #{schema.last}" do
            OverwriteParity.outcome([sql], schema).should eq(OverwriteParity::CLEAN)
          end
        end

        { {"UPDATE u SET s = upper(s) WHERE id = 7", ["CREATE INDEX expr ON u(lower(s))"]},
         {"UPDATE u SET id = 7 WHERE id = 7", ["CREATE INDEX expr ON u(lower(s))"]},
         {"UPDATE w SET v = v WHERE k = 'k9'", ["CREATE INDEX expr ON w(abs(v))", "CREATE INDEX plain ON w(v)"]},
        }.each do |sql, schema|
          it "writes the row and leaves its entry with the same bytes alone: #{sql}" do
            OverwriteParity.outcome([sql], schema).should eq(OverwriteParity::WRITTEN)
          end
        end

        context "at the boundary: equal under the index's collation, with other bytes" do
          it "writes the entry again" do
            OverwriteParity.outcome(["UPDATE u SET s = upper(s) WHERE id = 7"], ["CREATE INDEX expr ON u((s || '') COLLATE NOCASE)"]).should eq(OverwriteParity::WRITTEN)
          end
        end

        context "just past the boundary: the value is stored in the row (a STORED column)" do
          it "writes the entry again" do
            OverwriteParity.outcome(["UPDATE g SET s = s WHERE id = 7"], generated + ["CREATE INDEX gk ON g(k)"]).should eq(OverwriteParity::WRITTEN)
          end
        end
      end

      it "leaves an expression index alone when the SET column is absent from it" do
        OverwriteParity.outcome(["UPDATE u SET n = n WHERE id = 7"], ["CREATE INDEX expr ON u(lower(s))"]).should eq(OverwriteParity::CLEAN)
      end

      it "rewrites a partial index when SET names its key and the predicate still accepts the row" do
        OverwriteParity.outcome(["UPDATE u SET n = n WHERE id = 7"], ["CREATE INDEX part ON u(n) WHERE s IS NOT NULL"]).should eq(OverwriteParity::WRITTEN)
      end

      it "rewrites the unrelated index when a self-reference requires deletion of the old row" do
        schema = ["PRAGMA foreign_keys = ON", "CREATE TABLE f(id INTEGER PRIMARY KEY, parent REFERENCES f(id), body)",
                  "CREATE INDEX f_body ON f(body)", "INSERT INTO f VALUES(1, NULL, 9), (2, 1, 10)"]
        OverwriteParity.outcome(["UPDATE f SET parent = parent WHERE id = 2"], schema).should eq(OverwriteParity::WRITTEN)
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("index updates")
    end

    if SQLiteEngineReferenceLibrary.linked?
      context "when a WITHOUT ROWID table and its index grow together" do
        it "grows distinct columns in the primary and secondary records" do
          schema = ["CREATE TABLE x(k TEXT PRIMARY KEY, v BLOB, s TEXT) WITHOUT ROWID",
                    "CREATE INDEX xs ON x(s)",
                    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<30) " \
                    "INSERT INTO x SELECT 'k'||i, x'0102', 's'||i FROM n"]
          sql = "UPDATE x SET v = zeroblob(3000), s = hex(zeroblob(1500)) WHERE k = 'k5'"
          OverwriteParity.outcome([sql], schema).should eq(OverwriteParity::WRITTEN)
        end

        # With a two-byte key, a four-byte header and a 230-byte local
        # limit on 1,024-byte pages, the first spill is at 225 blob bytes.
        [224_u16, 225_u16, 3000_u16].each do |size|
          it "writes both entries in C's order at #{size} bytes" do
            OverwriteParity.outcome(["UPDATE w SET v = zeroblob(#{size}) WHERE k = 'k9'"], ["CREATE INDEX w_v ON w(v)"]).should eq(OverwriteParity::WRITTEN)
          end
        end

        # Every row of the table: those on its leaves and those on its
        # interior page, which C replaces there (k57 and k158).
        [20_u16, 224_u16, 225_u16, 3000_u16].each do |size|
          it "replaces each of the 200 rows where it is at #{size} bytes" do
            list_of_differing_keys = (1..200).map { |id| "k#{id}" }.reject do |key|
              OverwriteParity.outcome(["UPDATE w SET v = zeroblob(#{size}) WHERE k = '#{key}'"], ["CREATE INDEX w_v ON w(v)"]) == OverwriteParity::WRITTEN
            end
            list_of_differing_keys.should be_empty
          end
        end

        it "replaces rows on an interior page in one statement, growing and shrinking" do
          list_of_sql = [225_u16, 3000_u16, 1_u16].map { |size| "UPDATE w SET v = zeroblob(#{size}) WHERE k IN ('k57', 'k158')" }
          OverwriteParity.outcome(list_of_sql).should eq(OverwriteParity::WRITTEN)
        end

        it "leaves both trees unchanged for a missing key" do
          OverwriteParity.outcome(["UPDATE w SET v = zeroblob(225) WHERE k = 'missing'"], ["CREATE INDEX w_v ON w(v)"]).should eq(OverwriteParity::CLEAN)
        end
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("WITHOUT ROWID overflow updates")
    end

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
        differing, changed, other_pages = OverwriteParity.outcome(["UPDATE u SET s = 'row05' WHERE id = 5"])
        differing.should be_nil
        other_pages.should be_empty
        changed.should_not be_false
      end
    end

    # The largest legal page; one step past it (131,072 bytes) is not a
    # page size SQLite accepts, so the edge is the last case.
    context "at the boundary of a page: 65,536 bytes" do
      it "writes no page of an overflowing row whose payload keeps its bytes" do
        OverwriteParity.outcome(["UPDATE t SET b = b, n = n WHERE id = 10"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::CLEAN)
      end

      it "writes the leaf when the bytes kept on it change" do
        OverwriteParity.outcome(["UPDATE t SET b = x'01' || zeroblob(199999) WHERE id = 10"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::WRITTEN)
      end

      it "writes the first overflow page when its last bytes change" do
        OverwriteParity.outcome(["UPDATE t SET b = zeroblob(131000) || x'01' || zeroblob(68999) WHERE id = 10"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::WRITTEN)
      end

      it "writes the last overflow page when the last byte changes" do
        OverwriteParity.outcome(["UPDATE t SET b = zeroblob(199999) || x'01' WHERE id = 10"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::WRITTEN)
      end

      it "writes the leaf when the last byte of a payload kept whole on it changes" do
        OverwriteParity.outcome(["UPDATE t SET b = zeroblob(65489) || x'01' WHERE id = 11"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::WRITTEN)
        OverwriteParity.outcome(["UPDATE t SET b = b WHERE id = 11"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::CLEAN)
      end

      it "writes a WITHOUT ROWID row of the stored size over itself" do
        OverwriteParity.outcome(["UPDATE w SET v = 28 WHERE k = 'k9'"], page_size: OverwriteParity::LARGEST_PAGE).should eq(OverwriteParity::WRITTEN)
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
        differing, changed, other_pages = OverwriteParity.outcome(["UPDATE w SET v = 280 WHERE k = 'k9'"])
        differing.should be_nil
        other_pages.should be_empty
        changed.should_not be_false
      end
    end
  end
end
