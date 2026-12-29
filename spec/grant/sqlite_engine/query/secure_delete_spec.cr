require "spec"
require "file_utils"
require "../../../../src/grant/drivers/sqlite3/sqlite3/type"
require "../../../../src/grant/drivers/sqlite3/sqlite3/flags"
require "../../../../src/grant/drivers/sqlite3/sqlite3/engine"
require "../../../../src/grant/drivers/sqlite3/grant_engine"
require "../../../../src/grant/drivers/sqlite3/libsqlite3"
require "../../../support/sqlite_engine/reference_library"

# PRAGMA secure_delete (#241): with 1, C SQLite zeroes the bytes of every
# cell it removes from a page (freeSpace), the unused part of a page it
# empties (zeroPage), and every page it puts on the freelist (freePage2);
# with FAST (2) it zeroes cell space and emptied pages but leaves freed
# pages as they were; with 0 it zeroes none of them. Each case runs the same
# statements on Grant's engine and on libsqlite3, each on a file of its
# own, and compares the files page by page, byte for byte.
private module SecureDeleteDifferential
  alias Engine = Grant::SQLite3::Engine

  def self.outcome(database : Engine::Database, sql : String) : String
    code, statement = database.prepare(sql)
    return "#{code} #{database.error_message}" unless code == Engine::OK_CODE
    list_of_rows = [] of String
    step = Engine::ROW_CODE
    loop do
      step = statement.step
      break unless step == Engine::ROW_CODE
      list_of_rows << (0...statement.column_count).map { |column| statement.column_text(column) }.join('|')
    end
    message = step == Engine::DONE_CODE ? "" : database.error_message
    statement.finalize_statement
    "#{step} #{message} #{list_of_rows}"
  end

  def self.outcomes(engine : Engine, path : String, list_of_statements : Array(String)) : Array(String)
    code, database = engine.open(path)
    raise "open failed (#{code})" unless code == Engine::OK_CODE
    begin
      list_of_statements.map { |sql| "#{sql} => #{outcome(database, sql)}" }
    ensure
      database.close
    end
  end

  # Grant's outcomes and C's, statement by statement, each on a new file.
  def self.both(list_of_statements : Array(String)) : {Array(String), Array(String)}
    {run(Engine::GrantEngine.new, list_of_statements), run(Engine::LibSQLite3Engine.new, list_of_statements)}
  end

  def self.run(engine : Engine, list_of_statements : Array(String)) : Array(String)
    directory = File.tempname("secure-delete")
    Dir.mkdir_p(directory)
    begin
      outcomes(engine, File.join(directory, "main.db"), list_of_statements)
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Runs *list_of_statements* on a new main.db with *engine* and returns
  # the bytes of *file* in the same directory (DIR in a statement names
  # it) after the connection closed.
  def self.file_after(engine : Engine, list_of_statements : Array(String), file : String = "main.db") : Bytes
    directory = File.tempname("secure-delete")
    Dir.mkdir_p(directory)
    begin
      list = outcomes(engine, File.join(directory, "main.db"), list_of_statements.map(&.gsub("DIR", directory)))
      failed = list.find { |line| !line.includes?("=> 101 ") && !line.includes?("=> 100 ") }
      raise "#{engine.class.name}: #{failed}" if failed
      File.read(File.join(directory, file)).to_slice
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Whether Grant's *file* and C's still hold *text* after
  # *list_of_statements*.
  def self.holds_in_both(list_of_statements : Array(String), text : String, file : String = "main.db") : {Bool, Bool}
    needle = text.to_slice.hexstring
    {file_after(Engine::GrantEngine.new, list_of_statements, file).hexstring.includes?(needle),
     file_after(Engine::LibSQLite3Engine.new, list_of_statements, file).hexstring.includes?(needle)}
  end

  # Bytes 96 to 99 of the file: SQLITE_VERSION_NUMBER of the library that
  # last wrote it, which names the linked libsqlite3 rather than a layout.
  LIBRARY_VERSION = 96...100

  # The pages where the two *file*s differ, each with its first differing
  # offset (the library version excepted), or the sizes when they differ;
  # empty when the files are equal.
  def self.differences(list_of_statements : Array(String), file : String = "main.db") : Array(String)
    grant = file_after(Engine::GrantEngine.new, list_of_statements, file)
    c = file_after(Engine::LibSQLite3Engine.new, list_of_statements, file)
    return ["sizes #{grant.size} and #{c.size}"] if grant.size != c.size
    list = [] of String
    page_size = 4096
    (grant.size // page_size).times do |page|
      offset = page * page_size
      first = (0...page_size).find { |index| grant[offset + index] != c[offset + index] && !(page == 0 && LIBRARY_VERSION.includes?(index)) }
      list << "page #{page + 1} offset #{first}: grant #{grant[offset + first.not_nil!, 8].hexstring} c #{c[offset + first.not_nil!, 8].hexstring}" if first
    end
    list
  end

  # Rows with text that names them, so leftover bytes are easy to see.
  SETUP = [
    "PRAGMA journal_mode = DELETE",
    "CREATE TABLE t (id INTEGER PRIMARY KEY, body TEXT)",
    "CREATE INDEX t_body ON t (body)",
    "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r WHERE i < 300) INSERT INTO t SELECT i, 'secret-' || i || '-' || substr('abcdefghij', 1, i % 10) FROM r",
    "INSERT INTO t VALUES (1000, replace(hex(zeroblob(4000)), '00', 'SECRETBIG'))",
  ]

  # Statements that empty whole b-trees row by row (a WHERE clause keeps
  # them off the DROP TABLE path, whose page order is #226, and u has no
  # index, whose freelist after a full delete is #250) and roll back
  # a transaction.
  DROPS = ["CREATE TABLE u (a, b)", "INSERT INTO u SELECT id, body FROM t",
           "BEGIN", "DELETE FROM u WHERE a % 2 = 0", "ROLLBACK", "DELETE FROM u WHERE a > 0", "DELETE FROM t WHERE id > 0"]

  # Sets *mode*, then attaches DIR/aux.db and deletes a row there.
  def self.attached_list(mode : String) : Array(String)
    ["PRAGMA secure_delete = #{mode}", "ATTACH 'DIR/aux.db' AS aux", "PRAGMA aux.journal_mode = DELETE",
     "CREATE TABLE aux.s (id INTEGER PRIMARY KEY, body TEXT)",
     "INSERT INTO aux.s VALUES (1, 'kept'), (2, 'SECRETATTACHED'), (3, 'also kept')",
     "DELETE FROM aux.s WHERE id = 2"]
  end

  def self.list(mode : String, list_of_statements : Array(String)) : Array(String)
    ["PRAGMA secure_delete = #{mode}"] + SETUP + list_of_statements
  end

  # Deletes that free cells inside pages, empty pages, and free overflow
  # and b-tree pages.
  DELETES = [
    "DELETE FROM t WHERE id % 3 = 0",
    "DELETE FROM t WHERE id = 1000",
    "DELETE FROM t WHERE id BETWEEN 100 AND 250",
    "UPDATE t SET body = 'short' WHERE id % 7 = 1",
  ]
end

describe Grant::SQLiteEngine::PageEditor do
  describe ".new" do
    it "zeroes the bytes of removed cells with secure_delete = 1, byte for byte as C" do
      SecureDeleteDifferential.differences(SecureDeleteDifferential.list("1", SecureDeleteDifferential::DELETES)).should be_empty
    end

    context "at the boundary: FAST" do
      it_with_the_reference_library "zeroes removed cells and emptied pages but not freed pages, byte for byte as C" do
        SecureDeleteDifferential.differences(SecureDeleteDifferential.list("fast", SecureDeleteDifferential::DELETES)).should be_empty
      end
    end

    context "just past the boundary: secure_delete = 0" do
      it_with_the_reference_library "leaves the removed bytes in the file, as C does" do
        list = SecureDeleteDifferential.list("0", SecureDeleteDifferential::DELETES)
        SecureDeleteDifferential.differences(list).should be_empty
        SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, list).hexstring.should contain("secret-3-".to_slice.hexstring)
        SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, SecureDeleteDifferential.list("1", SecureDeleteDifferential::DELETES))
          .hexstring.should_not contain("secret-3-".to_slice.hexstring)
      end
    end
  end

  describe "#zero_page" do
    it "zeroes emptied and dropped b-tree pages with secure_delete = 1, byte for byte as C" do
      SecureDeleteDifferential.differences(SecureDeleteDifferential.list("1", SecureDeleteDifferential::DROPS)).should be_empty
    end

    context "at the boundary: FAST" do
      it_with_the_reference_library "matches C byte for byte" do
        SecureDeleteDifferential.differences(SecureDeleteDifferential.list("fast", SecureDeleteDifferential::DROPS)).should be_empty
      end
    end

    context "just past the boundary: off" do
      it_with_the_reference_library "matches C, which keeps the old bytes" do
        list = SecureDeleteDifferential.list("off", SecureDeleteDifferential::DROPS)
        SecureDeleteDifferential.differences(list).should be_empty
        SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, list).hexstring.should contain("SECRETBIG".to_slice.hexstring)
      end
    end
  end
end

describe Grant::SQLiteEngine::Pager do
  describe "#free_page" do
    it "zeroes and writes every freed page with secure_delete = 1, byte for byte as C" do
      list = SecureDeleteDifferential.list("1", ["DELETE FROM t WHERE id = 1000", "DELETE FROM t WHERE id > 50"])
      SecureDeleteDifferential.differences(list).should be_empty
      SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, list).hexstring.should_not contain("SECRETBIG".to_slice.hexstring)
    end

    context "at the boundary: FAST" do
      it_with_the_reference_library "leaves freed pages as they were, as C does" do
        list = SecureDeleteDifferential.list("FAST", ["DELETE FROM t WHERE id = 1000", "DELETE FROM t WHERE id > 50"])
        SecureDeleteDifferential.differences(list).should be_empty
      end
    end

    context "just past the boundary: set and then turned off" do
      it_with_the_reference_library "zeroes nothing, as C does" do
        list = SecureDeleteDifferential.list("1", ["PRAGMA secure_delete = 0", "DELETE FROM t WHERE id = 1000"])
        SecureDeleteDifferential.differences(list).should be_empty
        SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, list).hexstring.should contain("SECRETBIG".to_slice.hexstring)
      end
    end
  end

  describe "#secure_delete=" do
    it "takes each SecureDelete mode" do
      pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(Bytes.empty))
      pager.secure_delete = Grant::SQLiteEngine::SecureDelete::On
      pager.secure_delete.should eq(Grant::SQLiteEngine::SecureDelete::On)
    end

    context "at the boundary: Fast, the largest mode" do
      it "is fast_secure" do
        pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(Bytes.empty))
        pager.secure_delete = Grant::SQLiteEngine::SecureDelete::Fast
        pager.secure_delete.value.should eq(2_u8)
        pager.fast_secure?.should be_true
      end
    end

    context "just past the boundary: 3" do
      it "is no mode" do
        Grant::SQLiteEngine::SecureDelete.from_value?(3_u8).should be_nil
        expect_raises(Exception, "Unknown enum") { Grant::SQLiteEngine::SecureDelete.from_value(3_u8) }
      end
    end
  end

  describe "#fast_secure?" do
    it "is off by default" do
      Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(Bytes.empty)).fast_secure?.should be_false
    end

    context "at the boundary: secure_delete 1" do
      it "is on" do
        pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(Bytes.empty))
        pager.secure_delete = Grant::SQLiteEngine::SecureDelete::On
        pager.fast_secure?.should be_true
      end
    end

    context "just past the boundary: back to 0" do
      it "is off" do
        pager = Grant::SQLiteEngine::Pager.new(Grant::SQLiteEngine::MemoryByteSource.new(Bytes.empty))
        pager.secure_delete = Grant::SQLiteEngine::SecureDelete::On
        pager.secure_delete = Grant::SQLiteEngine::SecureDelete::Off
        pager.fast_secure?.should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe "#run" do
    it "answers each setting of PRAGMA secure_delete with C's row" do
      list = ["PRAGMA secure_delete = 1", "PRAGMA secure_delete", "PRAGMA secure_delete = fast", "PRAGMA secure_delete = FAST",
              "PRAGMA secure_delete = 2", "PRAGMA secure_delete = off", "PRAGMA secure_delete = maybe", "PRAGMA main.secure_delete = yes",
              "PRAGMA main.secure_delete", "SELECT * FROM pragma_secure_delete"]
      grant, c = SecureDeleteDifferential.both(list)
      grant.should eq(c)
    end

    it "opens the temp database for PRAGMA temp.secure_delete, as C does" do
      # Each read follows a setting: a new database's mode is a build
      # option (Apple's build starts it at FAST).
      list = ["PRAGMA temp.secure_delete = 1", "PRAGMA temp.secure_delete", "PRAGMA temp.secure_delete = fast",
              "PRAGMA temp.secure_delete", "PRAGMA main.secure_delete = 0", "PRAGMA main.secure_delete"]
      grant, c = SecureDeleteDifferential.both(list)
      grant.should eq(c)
    end

    context "at the boundary: an attached database" do
      it "takes a setting without a schema, and keeps its own with one, as C does" do
        list = ["ATTACH ':memory:' AS side", "PRAGMA secure_delete = 1", "PRAGMA side.secure_delete", "PRAGMA side.secure_delete = fast",
                "PRAGMA side.secure_delete", "PRAGMA main.secure_delete"]
        grant, c = SecureDeleteDifferential.both(list)
        grant.should eq(c)
      end
    end

    context "just past the boundary: an unknown schema" do
      it "is refused with C's error" do
        grant, c = SecureDeleteDifferential.both(["PRAGMA nowhere.secure_delete = 1"])
        grant.should eq(c)
        grant.first.should_not contain("101")
      end
    end
  end

  describe ".secure_delete_mode" do
    it "reads fast as Fast" do
      Grant::SQLiteEngine::Query::PragmaPlan.secure_delete_mode("Fast").should eq(Grant::SQLiteEngine::SecureDelete::Fast)
    end

    context "at the boundary: 2 written as a number" do
      it "is On, as sqlite3GetBoolean reads it" do
        Grant::SQLiteEngine::Query::PragmaPlan.secure_delete_mode("2").should eq(Grant::SQLiteEngine::SecureDelete::On)
      end
    end

    context "just past the boundary: a value that is no boolean" do
      it "is Off" do
        Grant::SQLiteEngine::Query::PragmaPlan.secure_delete_mode("faster").should_not eq(Grant::SQLiteEngine::SecureDelete::Fast)
        Grant::SQLiteEngine::Query::PragmaPlan.secure_delete_mode("faster").should eq(Grant::SQLiteEngine::SecureDelete::Off)
        Grant::SQLiteEngine::Query::PragmaPlan.secure_delete_mode("full").should eq(Grant::SQLiteEngine::SecureDelete::Off)
      end
    end
  end
end

describe Grant::SQLiteEngine::PageEditor do
  describe "#remove_cell" do
    context "with secure_delete on and one row in the table" do
      it_with_the_reference_library "zeroes the last cell of a page too under secure_delete, byte for byte as C" do
        list = SecureDeleteDifferential.list("1", ["CREATE TABLE u (a, b)", "INSERT INTO u VALUES (1, 'only-secret')", "DELETE FROM u WHERE a = 1"])
        SecureDeleteDifferential.differences(list).should be_empty
      end
    end

    context "at the boundary: the last cell with secure_delete off" do
      it_with_the_reference_library "leaves its bytes, as C does" do
        list = SecureDeleteDifferential.list("0", ["CREATE TABLE u (a, b)", "INSERT INTO u VALUES (1, 'only-secret')", "DELETE FROM u WHERE a = 1"])
        SecureDeleteDifferential.differences(list).should be_empty
        SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, list).hexstring.should contain("only-secret".to_slice.hexstring)
      end
    end

    context "just past the boundary: one of two cells" do
      it_with_the_reference_library "zeroes only the removed cell, as C does" do
        list = SecureDeleteDifferential.list("1", ["CREATE TABLE u (a, b)", "INSERT INTO u VALUES (1, 'kept-row'), (2, 'gone-row')", "DELETE FROM u WHERE a = 2"])
        SecureDeleteDifferential.differences(list).should be_empty
        bytes = SecureDeleteDifferential.file_after(Grant::SQLite3::Engine::GrantEngine.new, list).hexstring
        bytes.should_not contain("gone-row".to_slice.hexstring)
        bytes.should contain("kept-row".to_slice.hexstring)
      end
    end
  end
end

describe Grant::SQLiteEngine::BTreeWriter do
  describe "#free_tree" do
    # DROP TABLE frees its pages in another order than C (#226), so these
    # compare what each file still holds of the dropped rows.
    it "leaves no byte of a dropped table in the file with secure_delete = 1, as C" do
      list = SecureDeleteDifferential.list("1", ["DROP TABLE t"])
      SecureDeleteDifferential.holds_in_both(list, "secret-").should eq({false, false})
    end

    context "at the boundary: FAST" do
      it "keeps what C keeps of the freed pages" do
        list = SecureDeleteDifferential.list("fast", ["DROP TABLE t"])
        grant, c = SecureDeleteDifferential.holds_in_both(list, "SECRETBIG")
        grant.should eq(c)
      end
    end

    context "just past the boundary: off" do
      it "keeps the dropped rows' bytes, as C does" do
        list = SecureDeleteDifferential.list("0", ["DROP TABLE t"])
        SecureDeleteDifferential.holds_in_both(list, "secret-").should_not eq({false, false})
        SecureDeleteDifferential.holds_in_both(list, "secret-").should eq({true, true})
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::PragmaPlan do
  describe ".new" do
    it "names the secure_delete column when it sets the mode, as C does" do
      grant, c = SecureDeleteDifferential.both(["PRAGMA secure_delete = 1"])
      grant.should eq(c)
    end

    context "at the boundary: a schema-qualified read" do
      it "names the same column, as C does" do
        grant, c = SecureDeleteDifferential.both(["PRAGMA main.secure_delete = 0", "PRAGMA main.secure_delete"])
        grant.should eq(c)
      end
    end

    context "just past the boundary: an unknown schema read" do
      it "is refused, as C refuses it" do
        grant, c = SecureDeleteDifferential.both(["PRAGMA nowhere.secure_delete"])
        grant.should eq(c)
        grant.first.should_not contain("101")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#attach" do
    # A database attached after the PRAGMA takes main's mode (attachFunc),
    # so a delete in it zeroes the row as C's does.
    it "gives a database attached after secure_delete = 1 main's mode, byte for byte as C" do
      list = SecureDeleteDifferential.attached_list("1")
      SecureDeleteDifferential.both(["PRAGMA secure_delete = 1", "ATTACH ':memory:' AS aux", "PRAGMA aux.secure_delete"]).tap { |grant, c| grant.should eq(c) }
      SecureDeleteDifferential.differences(list, "aux.db").should be_empty
      SecureDeleteDifferential.holds_in_both(list, "SECRETATTACHED", "aux.db").should eq({false, false})
    end

    context "at the boundary: FAST" do
      it "gives the attached database FAST, byte for byte as C" do
        list = SecureDeleteDifferential.attached_list("fast")
        SecureDeleteDifferential.both(["PRAGMA secure_delete = fast", "ATTACH ':memory:' AS aux", "PRAGMA aux.secure_delete"]).tap { |grant, c| grant.should eq(c) }
        SecureDeleteDifferential.differences(list, "aux.db").should be_empty
        SecureDeleteDifferential.holds_in_both(list, "SECRETATTACHED", "aux.db").should eq({false, false})
      end
    end

    context "just past the boundary: secure_delete = 0" do
      it "leaves the deleted row in the attached file, as C does" do
        list = SecureDeleteDifferential.attached_list("0")
        SecureDeleteDifferential.differences(list, "aux.db").should be_empty
        SecureDeleteDifferential.holds_in_both(list, "SECRETATTACHED", "aux.db").should_not eq({false, false})
      end
    end
  end
end
