require "spec"
require "../../support/sqlite_engine/reference_library"
require "../../support/sqlite_engine/write_oracle"

# The comparison of two database files that the write differential specs end
# with (issue #354): it reads every row of every table, and a query that
# fails while a file is dumped is a difference, not a row both files share.
module WriteOracleSpecFixture
  # Runs *shared* on both sides, then *c_only* on C's file and *engine_only*
  # on the engine's, and returns the difference between the files.
  def self.file_difference(shared : Array(String), c_only : Array(String) = [] of String, engine_only : Array(String) = [] of String) : String?
    with_pair do |pair|
      shared.each { |sql| pair.step(sql).should be_nil }
      c_only.each { |sql| pair.c_step(sql).outcome.error.should be_nil }
      engine_only.each { |sql| pair.engine_step(sql).outcome.error.should be_nil }
      pair.file_difference
    end
  end

  # Runs the block with a dump limited to *row_limit* rows a query.
  def self.with_row_limit(row_limit : UInt32, &)
    previous = SQLiteWriteOracle::Pair.dump_row_limit
    SQLiteWriteOracle::Pair.dump_row_limit = row_limit
    begin
      yield
    ensure
      SQLiteWriteOracle::Pair.dump_row_limit = previous
    end
  end

  def self.with_pair(&)
    directory = File.tempname("grant-write-oracle-spec")
    pair = SQLiteWriteOracle::Pair.new(directory)
    begin
      yield pair
    ensure
      pair.close
      FileUtils.rm_rf(directory)
    end
  end
end

describe SQLiteWriteOracle::Pair do
  describe "#file_difference" do
    it "is nil when both files hold the same rows" do
      WriteOracleSpecFixture.file_difference([
        "CREATE TABLE empty (a)",
        "CREATE TABLE p (id INTEGER PRIMARY KEY AUTOINCREMENT, a, b)",
        "INSERT INTO p (a, b) VALUES (1, 'x'), (2.5, x'00'), (NULL, '')",
        "CREATE TABLE w (k TEXT PRIMARY KEY, v) WITHOUT ROWID",
        "INSERT INTO w VALUES ('a', 1), ('b', 2)",
      ]).should be_nil
    end

    it "names the first row whose value differs" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (a, b)", "INSERT INTO p VALUES (1, 'same')"],
        c_only: ["INSERT INTO p VALUES (2, 'c side')"],
        engine_only: ["INSERT INTO p VALUES (2, 'engine side')"])
      difference = difference.should_not be_nil
      difference.should contain("c side")
      difference.should contain("engine side")
    end

    it "reports a row only C's file holds" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (a)", "INSERT INTO p VALUES (1)"],
        c_only: ["INSERT INTO p VALUES (2)"])
      difference.should_not be_nil
    end

    it "reports a row only the engine's file holds" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (a)"],
        engine_only: ["INSERT INTO p VALUES (1)"])
      difference.should_not be_nil
    end

    it "reports equal values under different rowids" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (a)"],
        c_only: ["INSERT INTO p (rowid, a) VALUES (1, 'x')"],
        engine_only: ["INSERT INTO p (rowid, a) VALUES (2, 'x')"])
      difference.should_not be_nil
    end

    it "reads a WITHOUT ROWID table with a composite key" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE w (a, b, v, PRIMARY KEY (a, b)) WITHOUT ROWID", "INSERT INTO w VALUES (1, 1, 'same')"],
        c_only: ["INSERT INTO w VALUES (1, 2, 'c side')"],
        engine_only: ["INSERT INTO w VALUES (1, 2, 'engine side')"])
      difference.should_not(be_nil).should contain("engine side")
    end

    it "compares the rowids of a table whose text only mentions WITHOUT ROWID" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (a DEFAULT 'without rowid')"],
        c_only: ["INSERT INTO p (rowid) VALUES (1)"],
        engine_only: ["INSERT INTO p (rowid) VALUES (2)"])
      difference.should_not be_nil
    end

    it "reads a table whose name holds a quote" do
      difference = WriteOracleSpecFixture.file_difference(
        [%(CREATE TABLE "a""b" (x))],
        c_only: [%(INSERT INTO "a""b" VALUES ('c side'))],
        engine_only: [%(INSERT INTO "a""b" VALUES ('engine side'))])
      difference.should_not(be_nil).should contain("engine side")
    end

    it "reads the main table that a temp table of the same name hides" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE main.p (a)", "CREATE TEMP TABLE p (a)"],
        c_only: ["INSERT INTO main.p VALUES ('c side')"],
        engine_only: ["INSERT INTO main.p VALUES ('engine side')"])
      difference.should_not(be_nil).should contain("engine side")
    end

    it "compares the rowids of a table with a column named rowid" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (RowID TEXT)"],
        c_only: ["INSERT INTO p (_rowid_, rowid) VALUES (1, 'x')"],
        engine_only: ["INSERT INTO p (_rowid_, rowid) VALUES (2, 'x')"])
      difference.should_not(be_nil).should contain("C p i:1|")
    end

    it "compares the rowids of a table with columns named rowid and _rowid_" do
      difference = WriteOracleSpecFixture.file_difference(
        ["CREATE TABLE p (rowid TEXT, _rowid_ TEXT)"],
        c_only: ["INSERT INTO p (oid, rowid) VALUES (1, 'x')"],
        engine_only: ["INSERT INTO p (oid, rowid) VALUES (2, 'x')"])
      difference.should_not(be_nil).should contain("C p i:1|")
    end

    it "reports a table whose columns hide every name of the rowid" do
      difference = WriteOracleSpecFixture.file_difference(["CREATE TABLE p (rowid TEXT, _rowid_ TEXT, oid TEXT)"])
      difference.should_not(be_nil).should contain(%(main."p": columns named rowid, _rowid_, oid hide its rowid))
    end

    # macOS's own SQLite refuses every write to sqlite_master, which this
    # example needs to make a table C cannot read.
    if SQLiteEngineReferenceLibrary.apple_build?
      pending "reports a table neither file lets C read (macOS's own SQLite refuses the write to sqlite_master that sets it up)"
    else
      it "reports a table neither file lets C read" do
        WriteOracleSpecFixture.with_pair do |pair|
          pair.c_step("CREATE TABLE p (a)")
          pair.c_step("PRAGMA writable_schema = ON")
          insert = pair.c_step("INSERT INTO sqlite_master (type, name, tbl_name, rootpage, sql) " \
                               "VALUES ('table', 'v', 'v', 0, 'CREATE VIRTUAL TABLE v USING no_such_module(x)')")
          insert.outcome.error.should be_nil
          pair.copy_c_file_to_engine
          pair.file_difference.should_not(be_nil).should contain(%(main."v"))
        end
      end
    end

    context "at the boundary: a table that holds exactly the row limit" do
      it "is nil when the rows are equal" do
        WriteOracleSpecFixture.with_row_limit(3_u32) do
          WriteOracleSpecFixture.file_difference(
            ["CREATE TABLE p (a)", "INSERT INTO p VALUES (1), (2), (3)"]).should be_nil
        end
      end

      it "reports a difference in the last row" do
        WriteOracleSpecFixture.with_row_limit(3_u32) do
          difference = WriteOracleSpecFixture.file_difference(
            ["CREATE TABLE p (a)", "INSERT INTO p VALUES (1), (2)"],
            c_only: ["INSERT INTO p VALUES ('c side')"],
            engine_only: ["INSERT INTO p VALUES ('engine side')"])
          difference.should_not(be_nil).should contain("engine side")
        end
      end
    end

    context "just past the boundary: a table with one row more than the limit" do
      it "reports the table and the limit when the rows are equal" do
        WriteOracleSpecFixture.with_row_limit(3_u32) do
          difference = WriteOracleSpecFixture.file_difference(
            ["CREATE TABLE p (a)", "INSERT INTO p VALUES (1), (2), (3), (4)"])
          difference = difference.should_not be_nil
          difference.should contain(%(main."p"))
          difference.should contain("more than 3 rows")
        end
      end

      it "reports the extra row's table when only C's file is past the limit" do
        WriteOracleSpecFixture.with_row_limit(3_u32) do
          difference = WriteOracleSpecFixture.file_difference(
            ["CREATE TABLE p (a)", "INSERT INTO p VALUES (1), (2), (3)"],
            c_only: ["INSERT INTO p VALUES (4)"])
          difference = difference.should_not be_nil
          difference.should contain("dump of C's file")
          difference.should contain("more than 3 rows")
        end
      end
    end
  end
end
