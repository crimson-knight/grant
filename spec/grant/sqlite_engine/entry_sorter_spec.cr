require "spec"
require "../../../src/grant/sqlite_engine"

# Index entries sorted in bounded memory, by the key order of the index.
describe Grant::SQLiteEngine::EntrySorter do
  nocase = Grant::SQLiteEngine::KeyComparator.new(
    [Grant::SQLiteEngine::KeyColumn.new(Grant::SQLiteEngine::Collation::NoCase, false)], Grant::SQLiteEngine::TextEncoding::UTF8)
  sorter_of = ->(memory_limit : UInt32) do
    Grant::SQLiteEngine::EntrySorter.new(nocase, Grant::SQLiteEngine::TextEncoding::UTF8, memory_limit)
  end
  sorted = ->(sorter : Grant::SQLiteEngine::EntrySorter) do
    list = [] of Array(Grant::SQLiteEngine::Value)
    sorter.each_in_key_order { |entry| list << entry }
    list
  end
  entry_of = ->(text : String, rowid : Int32) { [text, rowid.to_i64] of Grant::SQLiteEngine::Value }
  size_of_entry = Grant::SQLiteEngine::EntrySorter.memory_size(entry_of.call("a", 1)).to_u32

  describe "#add_entry" do
    it "writes a batch when the entries take more than the limit" do
      sorter = sorter_of.call(size_of_entry * 2 - 1)
      sorter.add_entry(entry_of.call("b", 1))
      sorter.batch_count.should eq(0)
      sorter.add_entry(entry_of.call("a", 2))
      sorter.batch_count.should eq(1)
      sorter.add_entry(entry_of.call("B", 0))
      sorted.call(sorter).should eq([entry_of.call("a", 2), entry_of.call("B", 0), entry_of.call("b", 1)])
      sorter.batch_count.should eq(2)
      sorter.remove_file
    end

    context "at the boundary: entries that take exactly the limit" do
      it "keeps them in memory" do
        sorter = sorter_of.call(size_of_entry * 2)
        sorter.add_entry(entry_of.call("b", 1))
        sorter.add_entry(entry_of.call("a", 2))
        sorter.batch_count.should eq(0)
        sorted.call(sorter).should eq([entry_of.call("a", 2), entry_of.call("b", 1)])
      end
    end

    context "just past the boundary: a batch the temporary folder cannot take" do
      it "says so" do
        before = ENV["TMPDIR"]?
        ENV["TMPDIR"] = File.join(Dir.tempdir, "no-such-folder")
        sorter = sorter_of.call(size_of_entry - 1)
        expect_raises(Grant::SQLiteEngine::DatabaseFull, /disk is full: sorting an index failed in the temporary folder .*no-such-folder/) do
          sorter.add_entry(entry_of.call("a", 1))
        end
      ensure
        ENV["TMPDIR"] = before
      end
    end
  end

  # collar: none, a sum without bounds
  describe ".memory_size" do
    it "counts text and blobs by their bytes" do
      size_of = ->(value : Grant::SQLiteEngine::Value) { Grant::SQLiteEngine::EntrySorter.memory_size([value] of Grant::SQLiteEngine::Value) }
      (size_of.call("abc") - size_of.call("")).should eq(3)
      (size_of.call(Bytes.new(5)) - size_of.call(Bytes.empty)).should eq(5)
      size_of.call(nil).should eq(size_of.call(1_i64))
    end
  end

  # collar: none, an order has no bounds
  describe "#each_in_key_order" do
    it "yields nothing for no entries" do
      sorted.call(sorter_of.call(1_u32)).should be_empty
    end

    it "merges many batches into the order one sort in memory gives" do
      random = Random.new(455)
      list = Array.new(5_000) do |rowid|
        key = case random.rand(5)
              when 0 then nil
              when 1 then random.rand(100).to_i64
              when 2 then random.rand * 100
              when 3 then random.random_bytes(random.rand(20))
              else        ("aAbBcC".chars.sample(3, random)).join
              end
        [key, rowid.to_i64] of Grant::SQLiteEngine::Value
      end
      in_memory = sorter_of.call(UInt32::MAX)
      merged = sorter_of.call(2_000_u32)
      list.each { |entry| in_memory.add_entry(entry); merged.add_entry(entry) }
      sorted.call(merged).should eq(sorted.call(in_memory))
      merged.batch_count.should be > 100
      merged.remove_file
    end

    {
      "exactly what is read at a time" => 0,
      "one byte more"                  => 1,
    }.each do |title, extra|
      it "reads back a record of #{title}" do
        # Three bytes of header size and serial types, then the text.
        text = "x" * (Grant::SQLiteEngine::EntrySorter::READ_SIZE - 8 + extra)
        sorter = sorter_of.call(1_u32)
        [text, "a", text + "y"].each_with_index { |key, rowid| sorter.add_entry(entry_of.call(key, rowid)) }
        sorted.call(sorter).should eq([entry_of.call("a", 1), entry_of.call(text, 0), entry_of.call(text + "y", 2)])
        sorter.remove_file
      end
    end
  end

  # collar: none, it has one path
  describe "#remove_file" do
    it "leaves no temporary file, which has no name outside Windows from the start" do
      directory = File.tempname("entry-sorter")
      Dir.mkdir(directory)
      before = ENV["TMPDIR"]?
      ENV["TMPDIR"] = directory
      sorter = sorter_of.call(1_u32)
      sorter.add_entry(entry_of.call("a", 1))
      Dir.children(directory).size.should eq({{ flag?(:win32) ? 1 : 0 }})
      sorter.batch_count.should eq(1)
      sorter.remove_file
      Dir.children(directory).should be_empty
    ensure
      ENV["TMPDIR"] = before
      Dir.delete(directory) if directory
    end
  end
end

describe Grant::SQLiteEngine::IndexLayout do
  # collar: none, a yes or no without bounds
  describe "#same_index_key?" do
    layout = Grant::SQLiteEngine::IndexLayout.build(
      Grant::SQLiteEngine::SchemaEntry.new("index", "i", "t", 2_u32, "CREATE UNIQUE INDEX i ON t(a COLLATE NOCASE, b)"),
      Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a, b)"), Grant::SQLiteEngine::TextEncoding::UTF8)
    same = ->(left : Array(Grant::SQLiteEngine::Value), right : Array(Grant::SQLiteEngine::Value)) { layout.same_index_key?(left, right) }
    left = ["A", 1_i64, 1_i64] of Grant::SQLiteEngine::Value

    it "compares the key columns by their collations, not the rowid" do
      same.call(left, ["a", 1.0, 2_i64] of Grant::SQLiteEngine::Value).should be_true
    end

    it "tells keys apart by the last key column" do
      same.call(left, ["a", 2_i64, 1_i64] of Grant::SQLiteEngine::Value).should be_false
    end

    it "takes no two keys with a NULL for the same" do
      entry = ["a", nil, 1_i64] of Grant::SQLiteEngine::Value
      same.call(entry, entry).should be_false
    end
  end
end

# CREATE INDEX and REINDEX sort through it: 18 entries of a megabyte are more
# than it keeps in memory.
describe "CREATE INDEX and REINDEX of an index larger than the sorter's memory" do
  rows = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 18) " \
         "INSERT INTO t(a, big) SELECT i * 7 % 18, char(65 + i * 7 % 18) || hex(zeroblob(524288)) FROM n"
  open_session = -> do
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
  end
  run = ->(session : Grant::SQLiteEngine::Query::Session, sql : String) do
    query = session.prepare(sql)
    list = [] of Grant::SQLiteEngine::Value
    while query.step
      list << query.row[0]
    end
    list
  end

  it "holds every row in key order, before and after REINDEX" do
    session = open_session.call
    run.call(session, "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, big TEXT)")
    run.call(session, rows)
    run.call(session, "CREATE UNIQUE INDEX i ON t(big DESC)")
    2.times do
      run.call(session, "SELECT a FROM t INDEXED BY i ORDER BY big DESC").should eq((0_i64..17_i64).to_a.reverse)
      run.call(session, "PRAGMA integrity_check").should eq(["ok"])
      run.call(session, "REINDEX i")
    end
  end

  it "refuses two equal keys from different batches and leaves no index" do
    session = open_session.call
    run.call(session, "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, big TEXT)")
    run.call(session, rows)
    run.call(session, "INSERT INTO t(big) SELECT big FROM t WHERE id = 1")
    expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "UNIQUE constraint failed: t.big") do
      run.call(session, "CREATE UNIQUE INDEX i ON t(big)")
    end
    run.call(session, "SELECT count(*) FROM sqlite_schema WHERE type = 'index'").should eq([0_i64])
  end
end
