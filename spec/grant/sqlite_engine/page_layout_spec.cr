require "spec"
require "file_utils"
require "../../support/sqlite_engine/hot_journal_differential"
require "../../support/sqlite_engine/reference_library"

# Each pair starts with identical bytes. Check the whole file after each
# commit, including page 1 and unused parts of every freelist leaf, and
# have C's integrity_check read the file Grant leaves.
private module PageLayout
  alias Engine = Grant::SQLite3::Engine

  def self.run(database : Engine::Database, sql : String, code : UInt8 = 0_u8, message : String = "") : Nil
    actual = database.exec(sql)
    raise "#{sql}: #{actual} #{database.error_message}" unless actual == code
    database.error_message.should eq(message) unless code == Engine::OK_CODE
  end

  def self.open(engine : Symbol, path : String) : Engine::Database
    code, database = Engine.named(engine).open(path)
    raise "#{engine} open #{code}: #{database.error_message}" unless code == Engine::OK_CODE
    database
  end

  def self.difference(seed : String, list_of_statements : Array(String), page_size : UInt32 = 512_u32,
                      *, code : UInt8 = 0_u8, message : String = "") : String?
    directory = File.tempname("grant-page-layout")
    Dir.mkdir_p(directory)
    begin
      reference = File.join(directory, "reference.db")
      candidate = File.join(directory, "grant.db")
      unless seed.empty?
        original = open(:libsqlite3, reference)
        begin
          run(original, "PRAGMA page_size=#{page_size}; #{seed}")
        ensure
          original.close
        end
        File.write(candidate, File.read(reference))
      end
      reference_db = open(:libsqlite3, reference)
      grant = open(:grant, candidate)
      begin
        settings = "PRAGMA page_size=#{page_size}; PRAGMA secure_delete=0; PRAGMA journal_mode=DELETE"
        run(reference_db, settings)
        run(grant, settings)
        list_of_statements.each do |sql|
          run(reference_db, sql, code, message)
          run(grant, sql, code, message)
          expected = File.read(reference).to_slice
          actual = File.read(candidate).to_slice
          return "#{sql} file size: Grant #{actual.size}, C #{expected.size}" unless actual.size == expected.size
          if offset = (0...actual.size).find { |index| actual[index] != expected[index] }
            return "#{sql} page #{offset // page_size + 1} offset #{offset % page_size}: Grant #{actual[offset]}, C #{expected[offset]}"
          end
        end
        verdict = integrity(candidate)
        verdict == "ok" ? nil : "integrity_check: #{verdict}"
      ensure
        grant.close
        reference_db.close
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # What C's integrity_check says about the file at *path*.
  def self.integrity(path : String) : String
    database = open(:libsqlite3, path)
    begin
      first_value(database, "PRAGMA integrity_check")
    ensure
      database.close
    end
  end

  def self.first_value(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    raise "#{sql}: #{code} #{database.error_message}" unless code == Engine::OK_CODE
    begin
      statement.step
      statement.column_text(0)
    ensure
      statement.finalize_statement
    end
  end

  # The pages from the root of the b-tree *object_name* to its leftmost leaf
  # after C runs *seed*: the seed of a spec about several levels has them.
  def self.levels(seed : String, object_name : String, page_size : UInt32 = 512_u32) : UInt8
    path = File.tempname("grant-page-levels", ".db")
    database = open(:libsqlite3, path)
    begin
      run(database, "PRAGMA page_size=#{page_size}; #{seed}")
      page = first_value(database, "SELECT rootpage FROM sqlite_schema WHERE name = '#{object_name}'").to_u32
      bytes = File.read(path).to_slice
      depth = 1_u8
      # Page types 2 and 5 are interior; the first cell starts with its child.
      while bytes[(page - 1) * page_size].in?(2_u8, 5_u8)
        start = (page - 1) * page_size
        cell = IO::ByteFormat::BigEndian.decode(UInt16, bytes[start + 12, 2])
        page = IO::ByteFormat::BigEndian.decode(UInt32, bytes[start + cell, 4])
        depth += 1
      end
      depth
    ensure
      database.close
      File.delete?(path)
    end
  end

  # *count* rows whose *width*-byte text is out of order in the index `tb`.
  def self.indexed_rows(count : UInt16, width : UInt16, unique : Bool = false) : String
    "CREATE TABLE t(id INTEGER PRIMARY KEY, b TEXT, c); CREATE #{"UNIQUE " if unique}INDEX tb ON t(b); " \
    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<#{count}) " \
    "INSERT INTO t SELECT i, substr(printf('%05d', i*7919%#{count}) || hex(zeroblob(#{width})), 1, #{width}), i%5 FROM n"
  end

  # A table whose rows and entries fill every page of a small tree, so
  # deleting and growing rows moves entries through interior pages.
  RANGE_SEED = "CREATE TABLE t(id TEXT PRIMARY KEY, a TEXT, b DEFAULT 'x') WITHOUT ROWID; CREATE INDEX ta ON t(a); " \
               "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<300) " \
               "INSERT INTO t(id,a) SELECT (i*7919)%300, i*31%97 FROM n"

  SHUFFLE = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<400) " \
            "INSERT INTO t SELECT (i*7919)%400+1, 'a-' || ((i*104729)%9973), 'b-' || i FROM n"
end

describe "SQLite page layout" do
  if SQLiteEngineReferenceLibrary.linked?
    describe "an index built over existing rows" do
      # Twelve 35-byte blobs occupy 503 of 504 leaf bytes with their
      # cell pointers. The thirteenth promotes the twelfth key.
      [1_u8, 12_u8, 13_u8, 14_u8, 26_u8, 39_u8].each do |count|
        it "refills and deletes #{count} entries at the first and later splits" do
          seed = "CREATE TABLE u (a, b); WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<#{count}) " \
                 "INSERT INTO u SELECT i, zeroblob(35) FROM n"
          PageLayout.difference(seed, ["CREATE INDEX u_b ON u(b)", "DELETE FROM u WHERE a > 0"]).should be_nil
        end
      end

      [false, true].each do |indexed|
        it "matches the freelist after deleting a 36,000-byte entry (indexed=#{indexed})" do
          list_of_statements = [
            "CREATE TABLE u (a, b)",
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<301) " \
            "INSERT INTO u SELECT i, 'secret-' || i || '-' || substr('abcdefghij', 1, i % 10) FROM n",
            "INSERT INTO u VALUES (1000, replace(hex(zeroblob(4000)), '00', 'SECRETBIG'))",
          ]
          list_of_statements << "CREATE INDEX u_b ON u (b)" if indexed
          list_of_statements << "DELETE FROM u WHERE a > 0"
          list_of_statements << "DELETE FROM u WHERE a > 0"
          PageLayout.difference("", list_of_statements, 4096_u32).should be_nil
        end
      end
    end

    describe "index mutation order" do
      [
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT)",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT); CREATE INDEX ta ON t(a)",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b TEXT); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b)",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE ON CONFLICT REPLACE, b TEXT UNIQUE); CREATE INDEX tc ON t(a,b)",
        "CREATE TABLE t(id TEXT PRIMARY KEY, a TEXT, b TEXT) WITHOUT ROWID; CREATE INDEX ta ON t(a) WHERE id % 2 = 0",
        "CREATE TABLE t(id TEXT PRIMARY KEY, a TEXT, b TEXT) WITHOUT ROWID; CREATE INDEX ta ON t(a)",
        "CREATE TABLE t(id TEXT, a TEXT UNIQUE, b TEXT, PRIMARY KEY(id)) WITHOUT ROWID; CREATE INDEX tb ON t(b)",
      ].each do |schema|
        it "matches inserts and deletes for #{schema}" do
          PageLayout.difference(schema, [PageLayout::SHUFFLE, "DELETE FROM t WHERE id % 3 = 0", "DELETE FROM t WHERE id > 0"]).should be_nil
        end
      end
    end

    describe Grant::SQLiteEngine::Query::WriteRun do
      describe "#insert_row" do
        it "writes the secondary before the WITHOUT ROWID key for 400 shuffled rows" do
          seed = "CREATE TABLE w (k TEXT PRIMARY KEY, a TEXT) WITHOUT ROWID; CREATE INDEX w_a ON w (a)"
          sql = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<400) " \
                "INSERT INTO w SELECT 'k'||((i*7919)%400+1), 'label-'||((i*104729)%9973) FROM n"
          PageLayout.difference(seed, [sql, "DELETE FROM w WHERE k < 'k2'"]).should be_nil
        end

        it "writes two indexes that split on the same insert in reverse creation order" do
          schema = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b)"
          sql = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<400) " \
                "INSERT INTO t SELECT (i*7919)%400+1, 'a'||i, 'b'||i FROM n"
          PageLayout.difference(schema, [sql, "DELETE FROM t WHERE id % 3 = 0"]).should be_nil
        end

        context "at the boundary of the REPLACE group" do
          it "writes a newer REPLACE constraint after the ordinary UNIQUE constraint" do
            schema = "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE ON CONFLICT REPLACE)"
            PageLayout.difference(schema, [PageLayout::SHUFFLE, "DELETE FROM t WHERE id % 3 = 0"]).should be_nil
          end
        end

        context "just past the boundary of uniqueness" do
          it "refuses the duplicate and retains the original entries" do
            seed = "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE); INSERT INTO t VALUES(1, 2, 3)"
            PageLayout.difference(seed, ["INSERT INTO t VALUES(2, 2, 4)"], code: 19_u8, message: "UNIQUE constraint failed: t.a").should be_nil
          end
        end
      end

      describe "#update_row" do
        # Every row that qualifies grows, those on interior pages included.
        ["id > '2'", "id >= '0'", "id BETWEEN '15' AND '28'", "id = '150'"].each do |where|
          it "replaces WITHOUT ROWID rows where they are for UPDATE WHERE #{where}" do
            PageLayout.difference(PageLayout::RANGE_SEED, ["UPDATE t SET b=zeroblob(90) WHERE #{where}",
                                                           "UPDATE t SET b=zeroblob(700) WHERE #{where}",
                                                           "UPDATE t SET b='y' WHERE #{where}"]).should be_nil
          end
        end

        it "writes a row of the same size over the old one" do
          PageLayout.difference(PageLayout::RANGE_SEED, ["UPDATE t SET b='z' WHERE id >= '0'", "UPDATE t SET b='w' WHERE id = '150'"]).should be_nil
        end

        context "at the boundary of the smallest key" do
          it "replaces the first row" do
            PageLayout.difference(PageLayout::RANGE_SEED, ["UPDATE t SET b=zeroblob(700) WHERE id = (SELECT min(id) FROM t)"]).should be_nil
          end
        end

        context "just past the boundary of the largest key" do
          it "changes nothing" do
            PageLayout.difference(PageLayout::RANGE_SEED, ["UPDATE t SET b=zeroblob(700) WHERE id > '99z'"]).should be_nil
          end
        end

        # At 1,024 bytes a row of 973 blob bytes and a row that keeps 969
        # local bytes and a 4-byte overflow pointer take the same space, so
        # C writes the new cell over the old one.
        [968_u16, 969_u16, 970_u16, 971_u16, 972_u16, 973_u16, 974_u16, 975_u16].each do |size|
          it "writes a row that starts to spill over a kept row of #{size} bytes" do
            seed = "CREATE TABLE t(id INTEGER PRIMARY KEY, b); INSERT INTO t VALUES(1, 'a'), (2, zeroblob(#{size}))"
            PageLayout.difference(seed, ["UPDATE t SET b=zeroblob(#{size.to_u32 + 1016}) WHERE id=2",
                                         "UPDATE t SET b=zeroblob(#{size.to_u32 + 1020}) WHERE id=2"], 1024_u32).should be_nil
          end
        end
      end

      describe "#index_entries_into" do
        it "orders the entries reused across shuffled inserts and deletes" do
          schema = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b); CREATE INDEX tc ON t(a,b)"
          PageLayout.difference(schema, [PageLayout::SHUFFLE, "DELETE FROM t WHERE id % 3 = 0", "DELETE FROM t WHERE id > 0"]).should be_nil
        end

        context "at the boundary of a partial index" do
          it "includes the last accepted row before the primary key" do
            seed = "CREATE TABLE t(k TEXT PRIMARY KEY, v) WITHOUT ROWID; CREATE INDEX tv ON t(v) WHERE k <= 'b'"
            PageLayout.difference(seed, ["INSERT INTO t VALUES('b', zeroblob(800))"]).should be_nil
          end
        end

        context "just past the boundary of a partial index" do
          it "omits the secondary slot when the next row does not qualify" do
            seed = "CREATE TABLE t(k TEXT PRIMARY KEY, v) WITHOUT ROWID; CREATE INDEX tv ON t(v) WHERE k <= 'b'"
            PageLayout.difference(seed, ["INSERT INTO t VALUES('b', zeroblob(800)), ('c', zeroblob(800))"]).should be_nil
          end
        end
      end

      describe "#index_entries" do
        it "rebuilds the entries for a change of rowid" do
          seed = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b); INSERT INTO t VALUES(1, 2, 3)"
          PageLayout.difference(seed, ["UPDATE t SET id=2, a=zeroblob(700), b=zeroblob(800) WHERE id=1"]).should be_nil
        end

        context "at the boundary of one participating secondary" do
          it "rewrites the only index" do
            seed = "CREATE TABLE t(id INTEGER PRIMARY KEY, a); CREATE INDEX ta ON t(a); INSERT INTO t VALUES(1, 2)"
            PageLayout.difference(seed, ["UPDATE t SET id=2 WHERE id=1"]).should be_nil
          end
        end

        context "just past the boundary with the last index absent" do
          it "changes the table entry alone" do
            PageLayout.difference("CREATE TABLE t(id INTEGER PRIMARY KEY, a); INSERT INTO t VALUES(1, 2)", ["UPDATE t SET id=2 WHERE id=1"]).should be_nil
          end
        end
      end
    end

    describe Grant::SQLiteEngine::Query::WithoutRowidScan do
      describe ".scan_layout" do
        it "visits a primary key range in primary order despite a descending secondary" do
          seed = "CREATE TABLE t(id TEXT PRIMARY KEY, a TEXT, b TEXT) WITHOUT ROWID; CREATE INDEX ta ON t(a DESC)"
          PageLayout.difference(seed, [PageLayout::SHUFFLE, "DELETE FROM t WHERE id % 3 = 0", "DELETE FROM t WHERE id > 0"]).should be_nil
        end

        context "at the boundary of the primary key range" do
          it "deletes the first qualifying key" do
            seed = "CREATE TABLE t(id TEXT PRIMARY KEY, a TEXT, b TEXT) WITHOUT ROWID; CREATE INDEX ta ON t(a)"
            PageLayout.difference(seed, [PageLayout::SHUFFLE, "DELETE FROM t WHERE id >= '1'"]).should be_nil
          end
        end

        context "just past the boundary of the largest text key" do
          it "deletes nothing" do
            seed = "CREATE TABLE t(id TEXT PRIMARY KEY, a TEXT, b TEXT) WITHOUT ROWID; CREATE INDEX ta ON t(a)"
            PageLayout.difference(seed, [PageLayout::SHUFFLE, "DELETE FROM t WHERE id > '99'"]).should be_nil
          end
        end
      end
    end

    describe "sqlite_schema reservation" do
      [
        "CREATE TABLE u (id INTEGER PRIMARY KEY, label TEXT)",
        "CREATE TABLE u (id INTEGER PRIMARY KEY, label TEXT UNIQUE)",
        "CREATE TABLE u (id INTEGER PRIMARY KEY, label TEXT UNIQUE, value UNIQUE)",
        "CREATE TABLE u (id TEXT PRIMARY KEY, label TEXT) WITHOUT ROWID",
        "CREATE TABLE u (id TEXT PRIMARY KEY, label TEXT UNIQUE) WITHOUT ROWID",
        "CREATE TABLE u (id TEXT, label TEXT UNIQUE, PRIMARY KEY(id)) WITHOUT ROWID",
      ].each do |sql|
        it "stores C's schema cells for #{sql}" do
          PageLayout.difference("", [sql]).should be_nil
        end
      end

      # Page 1 needs a free block the placeholder fits in before the
      # reservation of a later row shows.
      freeblock = "CREATE TABLE q(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT IGNORE, b, c DEFAULT 7)"
      {
        "the first AUTOINCREMENT table"               => [freeblock, "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a UNIQUE, b UNIQUE)"],
        "the first AUTOINCREMENT table, no index"     => [freeblock, "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a)"],
        "the first AUTOINCREMENT table in a new file" => ["CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a UNIQUE)"],
        "the second AUTOINCREMENT table"              => [freeblock, "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a UNIQUE)",
                                             "CREATE TABLE u(id INTEGER PRIMARY KEY AUTOINCREMENT, a UNIQUE)", "INSERT INTO u(a) VALUES(1)"],
        "a view"       => [freeblock, "CREATE VIEW v AS SELECT a FROM q", "CREATE VIEW w AS SELECT b FROM q"],
        "sqlite_stat1" => [freeblock, "INSERT INTO q VALUES(1,2,3,4)", "ANALYZE"],
      }.each do |name, list_of_statements|
        it "reserves the row of #{name}" do
          PageLayout.difference("", list_of_statements).should be_nil
        end
      end

      it "keeps the placeholder freeblock across INSERT and REPLACE" do
        PageLayout.difference("", ["CREATE TABLE t (k TEXT PRIMARY KEY, v)",
                                   "INSERT INTO t VALUES ('a', 1), ('b', 2), ('c', 3)",
                                   "REPLACE INTO t VALUES ('b', 20)"], 4096_u32).should be_nil
      end
    end

    describe Grant::SQLiteEngine::Database do
      describe "#drop" do
        it "destroys multiple indexes in descending root order" do
          seed = "CREATE TABLE t(a,b); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b); INSERT INTO t VALUES(zeroblob(700), zeroblob(800))"
          PageLayout.difference(seed, ["DROP TABLE t"]).should be_nil
        end

        # C deletes the trigger rows before the table's other rows, the
        # newest first. `o` keeps rows of its own among them.
        table = "CREATE TABLE t(a,b)"
        other = "CREATE TABLE o(x)"
        first = "CREATE TRIGGER g AFTER INSERT ON t BEGIN SELECT 0; END"
        second = "CREATE TRIGGER g2 BEFORE DELETE ON t BEGIN SELECT 2; END"
        third = "CREATE TRIGGER g3 AFTER UPDATE ON t BEGIN SELECT 'three'; END"
        index = "CREATE INDEX ta ON t(a)"
        {
          "one trigger"                                 => [table, first],
          "one trigger and another table"               => [table, other, first],
          "one trigger before an index"                 => [table, first, index, other],
          "two triggers"                                => [table, first, second],
          "two triggers around an index"                => [table, first, index, second, other],
          "three triggers among other rows"             => [table, first, other, second, index, third],
          "a trigger on another table"                  => [table, other, first, "CREATE TRIGGER og AFTER INSERT ON o BEGIN SELECT 1; END"],
          "a trigger that writes sqlite_sequence later" => ["CREATE TABLE t(a INTEGER PRIMARY KEY AUTOINCREMENT, b UNIQUE)", first, other, second,
                                                            "INSERT INTO t(b) VALUES(1),(2)"],
        }.each do |name, list_of_statements|
          [512_u32, 4096_u32].each do |page_size|
            it "drops a table with #{name} on #{page_size}-byte pages" do
              PageLayout.difference("", list_of_statements + ["DROP TABLE t", "CREATE TABLE n(z)"], page_size).should be_nil
            end
          end
        end

        it "drops a view's triggers before the view" do
          PageLayout.difference("", [table, "CREATE VIEW v AS SELECT a FROM t", other,
                                     "CREATE TRIGGER vg INSTEAD OF INSERT ON v BEGIN SELECT 0; END",
                                     "CREATE TRIGGER vh INSTEAD OF DELETE ON v BEGIN SELECT 1; END",
                                     "DROP VIEW v", "CREATE TABLE n(z)"]).should be_nil
        end

        context "at the boundary of the last index" do
          it "frees the only index before its table" do
            PageLayout.difference("CREATE TABLE t(a); CREATE INDEX ta ON t(a)", ["DROP TABLE t"]).should be_nil
          end
        end

        context "just past the boundary of an existing table" do
          it "refuses a missing table and keeps the schema unchanged" do
            PageLayout.difference("CREATE TABLE u(x)", ["DROP TABLE t"], code: 1_u8, message: "no such table: t").should be_nil
          end
        end
      end
    end

    describe "#rebuild_index" do
      # A 512-byte index page holds seven 60-byte keys: the eighth makes a
      # second level. Before 3d28dae0 Grant left the root on the freelist
      # while it was in use, so REINDEX failed or wrote a damaged file.
      {1_u16 => 1_u8, 7_u16 => 1_u8, 8_u16 => 2_u8, 10_u16 => 2_u8, 200_u16 => 3_u8, 2000_u16 => 5_u8}.each do |count, levels|
        it "refills an index of #{count} entries on #{levels} level#{"s" if levels > 1}" do
          seed = PageLayout.indexed_rows(count, 60_u16)
          PageLayout.levels(seed, "tb").should eq(levels)
          PageLayout.difference(seed, ["REINDEX tb", "REINDEX t", "REINDEX"]).should be_nil
        end
      end

      context "at the boundary of one page" do
        it "refills seven entries in the root" do
          PageLayout.difference(PageLayout.indexed_rows(7_u16, 60_u16), ["REINDEX tb"]).should be_nil
        end
      end

      context "just past the boundary of one page" do
        it "refills eight entries under the same root" do
          PageLayout.difference(PageLayout.indexed_rows(8_u16, 60_u16), ["REINDEX tb"]).should be_nil
        end
      end

      [79_u16, 80_u16, 1500_u16].each do |count|
        it "refills an index of #{count} entries on 4,096-byte pages" do
          PageLayout.difference(PageLayout.indexed_rows(count, 60_u16), ["REINDEX"], 4096_u32).should be_nil
        end
      end

      it "refills entries kept on overflow pages" do
        seed = PageLayout.indexed_rows(60_u16, 900_u16)
        PageLayout.levels(seed, "tb").should be >= 2
        PageLayout.difference(seed, ["REINDEX tb", "REINDEX tb"]).should be_nil
      end

      it "refills several indexes of one table, one of them partial" do
        seed = PageLayout.indexed_rows(400_u16, 40_u16, unique: true) + "; CREATE INDEX tc ON t(c, b); CREATE INDEX tp ON t(b) WHERE c = 2"
        PageLayout.difference(seed, ["REINDEX t", "REINDEX"]).should be_nil
      end

      it "leaves a tree and a freelist that later writes use" do
        PageLayout.difference(PageLayout.indexed_rows(500_u16, 50_u16), [
          "REINDEX",
          "DELETE FROM t WHERE id % 3 = 0",
          "INSERT INTO t SELECT id + 1000, b || 'n', c FROM t",
          "REINDEX tb",
          "DELETE FROM t",
          "REINDEX",
        ]).should be_nil
      end

      it "puts the old tree back on rollback" do
        PageLayout.difference(PageLayout.indexed_rows(200_u16, 60_u16), ["BEGIN; REINDEX; ROLLBACK", "INSERT INTO t VALUES(900, 'n', 1)"]).should be_nil
      end
    end

    describe "#clear_tree" do
      context "at the boundary of a single leaf" do
        it "keeps the root of a one-row table" do
          PageLayout.difference("CREATE TABLE t(x); INSERT INTO t VALUES(1)", ["DELETE FROM t"]).should be_nil
        end
      end

      context "just past the boundary of a single leaf" do
        it "releases the overflow pages while retaining the root" do
          PageLayout.difference("CREATE TABLE t(x); INSERT INTO t VALUES(zeroblob(1300))", ["DELETE FROM t"]).should be_nil
        end
      end

      [0_u16, 10_u16, 11_u16, 60_u16, 300_u16].each do |count|
        seed = "CREATE TABLE t (id INTEGER PRIMARY KEY, body BLOB); " \
               "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<#{count}) " \
               "INSERT INTO t SELECT i, zeroblob(40) FROM n WHERE i<=#{count}"
        it "clears #{count} rows and retains the root for reuse" do
          PageLayout.difference(seed, ["DELETE FROM t", "INSERT INTO t VALUES (1, zeroblob(800))"]).should be_nil
        end
        it "drops #{count} rows and reuses the freed pages" do
          PageLayout.difference(seed, ["DROP TABLE t", "CREATE TABLE other (x)"]).should be_nil
        end
      end

      it "clears an indexed WITHOUT ROWID table and counts promoted keys" do
        seed = "CREATE TABLE t(id TEXT PRIMARY KEY, body BLOB) WITHOUT ROWID; CREATE INDEX ti ON t(body); " \
               "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<60) INSERT INTO t SELECT i, zeroblob(40) FROM n; " \
               "CREATE TABLE counts(n)"
        PageLayout.difference(seed, ["DELETE FROM t", "INSERT INTO counts VALUES(changes())", "DELETE FROM t", "INSERT INTO counts VALUES(changes())"]).should be_nil
      end

      it "retains row-by-row effects with a DELETE trigger" do
        seed = "CREATE TABLE t(x); INSERT INTO t VALUES(1),(2); CREATE TABLE seen(x); " \
               "CREATE TRIGGER td AFTER DELETE ON t BEGIN INSERT INTO seen VALUES(old.x); END"
        PageLayout.difference(seed, ["DELETE FROM t"]).should be_nil
      end

      it "preserves the original root and its contents across rollback" do
        seed = "CREATE TABLE t(x); INSERT INTO t VALUES(zeroblob(1300)),(42)"
        PageLayout.difference(seed, ["BEGIN; DELETE FROM t; ROLLBACK", "INSERT INTO t VALUES (3)"]).should be_nil
      end

      ["DELETE FROM t", "DROP TABLE t"].each do |sql|
        it "releases child and overflow pages in C's order for #{sql}" do
          seed = "CREATE TABLE t(id INTEGER PRIMARY KEY, body BLOB); CREATE INDEX ti ON t(body); CREATE INDEX tj ON t(body,id); " \
                 "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<60) INSERT INTO t SELECT i, zeroblob(700+i) FROM n"
          PageLayout.difference(seed, [sql]).should be_nil
        end
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("whole-file page layout")
  end
end
