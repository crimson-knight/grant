require "spec"
require "../../../../src/grant/sqlite_engine"

# The cursors, row sources and transactions a paused SELECT rests on, driven
# directly. `paused_read_spec.cr` compares the same paths with C.
private module HeldCursor
  alias Core = Grant::SQLiteEngine
  alias Query = Grant::SQLiteEngine::Query

  # A session on t(id, b), ids 2, 4 ... 400 and b = 1000 - id, indexed by tb.
  # Its 512-byte pages give both trees interior pages.
  def self.session : Query::Session
    pager = Core::Pager.open_read_write(Core::MemoryFileSystem.new, "held.db", page_size: 512)
    session = Query::Session.new(Core::Database.new(pager))
    write(session, "CREATE TABLE t(id INTEGER PRIMARY KEY, b)")
    write(session, "CREATE INDEX tb ON t(b)")
    write(session, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<200) INSERT INTO t SELECT i*2, 1000-i*2 FROM n")
    session
  end

  def self.write(session : Query::Session, sql : String) : Nil
    session.prepare(sql).step
  end

  def self.root_page(session : Query::Session, name : String) : UInt32
    session.database.schema.list_of_entries.find! { |entry| entry.object_name == name }.root_page
  end

  def self.rows(session : Query::Session, reverse : Bool = false) : Query::TableCursor
    Query::TableCursor.new(session.database, root_page(session, "t"), reverse)
  end

  def self.entries(session : Query::Session, reverse : Bool = false) : Query::IndexCursor
    order = Query::IndexOrder.new([Core::Collation::Binary] of Core::Collation, [false])
    Query::IndexCursor.new(session.database, root_page(session, "tb"), order, reverse)
  end

  # *sql* after its first row, registered as the driver registers it.
  def self.paused(session : Query::Session, sql : String = "SELECT id FROM t") : Query::PreparedQuery
    query = session.prepare(sql)
    session.begin_statement_read
    session.add_open_read(query)
    query.step.should be_true
    query
  end

  # Every row *sql* gives.
  def self.all(session : Query::Session, sql : String) : Array(Array(Core::Value))
    query = session.prepare(sql)
    list_of_rows = [] of Array(Core::Value)
    while query.step
      list_of_rows << query.row.dup
    end
    list_of_rows
  end
end

describe "a cursor held across a write" do
  describe "#first" do
    it "starts reverse scans at the rightmost table and index cells" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session, reverse: true)
      entries = HeldCursor.entries(session, reverse: true)
      rows.first.should be_true
      rows.rowid.should eq(400)
      entries.first.should be_true
      entries.record.should eq([998, 2])
    end

    context "at the boundary of one row" do
      it "returns the only entry once at the largest signed rowid" do
        session = HeldCursor.session
        HeldCursor.write(session, "DELETE FROM t")
        HeldCursor.write(session, "INSERT INTO t VALUES(9223372036854775807, 0)")
        rows = HeldCursor.rows(session, reverse: true)
        rows.first.should be_true
        rows.rowid.should eq(Int64::MAX)
        rows.advance.should be_false
      end
    end

    context "just past the boundary after the only key disappears" do
      it "leaves neither cursor on a cell" do
        session = HeldCursor.session
        HeldCursor.write(session, "DELETE FROM t")
        {HeldCursor.rows(session, reverse: true), HeldCursor.entries(session, reverse: true)}.each do |cursor|
          cursor.first.should be_false
          cursor.valid?.should be_false
          cursor.advance.should be_false
        end
      end
    end
  end

  describe "#seek" do
    it "keeps a missing key's predecessor through another save before advancing" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session, reverse: true)
      entries = HeldCursor.entries(session, reverse: true)
      rows.seek(200_i64).should be_true
      entries.seek([800_i64] of Grant::SQLiteEngine::Value).should be_true
      {rows, entries}.each(&.save_position)
      HeldCursor.write(session, "DELETE FROM t WHERE id=200")
      {rows, entries}.each do |cursor|
        cursor.saved?.should be_true
        cursor.restore_position.should be_false
        cursor.valid?.should be_false
        cursor.save_position
        cursor.saved?.should be_true
      end
      HeldCursor.write(session, "DELETE FROM t WHERE id=4")
      rows.advance.should be_true
      rows.rowid.should eq(198)
      entries.advance.should be_true
      entries.record.should eq([798, 202])
      entries.advance.should be_true
      entries.record.should eq([796, 204])
    end

    it "moves to the first entry at or after the key" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session)
      rows.seek(199_i64).should be_true
      rows.rowid.should eq(200)
      entries = HeldCursor.entries(session)
      entries.seek([799_i64] of Grant::SQLiteEngine::Value).should be_true
      entries.record.should eq([800, 200])
    end

    it "gives up a saved place" do
      rows = HeldCursor.rows(HeldCursor.session)
      rows.seek(200_i64)
      rows.save_position
      rows.seek(2_i64).should be_true
      rows.saved?.should be_false
      rows.rowid.should eq(2)
    end

    context "at the boundary of the last entry" do
      it "stops on it" do
        session = HeldCursor.session
        rows = HeldCursor.rows(session)
        rows.seek(400_i64).should be_true
        rows.rowid.should eq(400)
        entries = HeldCursor.entries(session)
        entries.seek([998_i64] of Grant::SQLiteEngine::Value).should be_true
        entries.record.should eq([998, 2])
      end
    end

    context "just past the boundary of the last entry" do
      it "finds none" do
        session = HeldCursor.session
        HeldCursor.rows(session).seek(401_i64).should be_false
        HeldCursor.entries(session).seek([999_i64] of Grant::SQLiteEngine::Value).should be_false
      end
    end
  end

  describe "#advance" do
    it "walks every leaf and interior index entry backward after the first key disappears" do
      session = HeldCursor.session
      HeldCursor.write(session, "BEGIN")
      HeldCursor.write(session, "UPDATE t SET b = b + 1")
      query = HeldCursor.paused(session, "SELECT b FROM t ORDER BY b DESC")
      query.row.should eq([999])
      HeldCursor.write(session, "ROLLBACK")
      query.row.should eq([999])
      200_u8.times do |position|
        query.step.should be_true
        query.row.should eq([998_i64 - position.to_i64 * 2])
      end
      query.step.should be_false
    end

    it "resumes at the preceding rowid and crosses table pages after rollback" do
      session = HeldCursor.session
      HeldCursor.write(session, "BEGIN")
      HeldCursor.write(session, "UPDATE t SET b = b + 1")
      HeldCursor.write(session, "INSERT INTO t VALUES(201, 799)")
      query = HeldCursor.paused(session, "SELECT id, b FROM t WHERE id <= 201 AND id >= 4 ORDER BY id DESC")
      query.row.should eq([201, 799])
      HeldCursor.write(session, "ROLLBACK")
      99_u8.times do |position|
        query.step.should be_true
        rowid = 200_i64 - position.to_i64 * 2
        query.row.should eq([rowid, 1000_i64 - rowid])
      end
      query.step.should be_false
    end

    it "reads one row within 16 KiB before the rest of a descending index scan" do
      query = HeldCursor.session.prepare("SELECT b FROM t ORDER BY b DESC")
      before = GC.stats.total_bytes
      has_row = query.step
      allocated = GC.stats.total_bytes - before
      has_row.should be_true
      allocated.should be < 16_384_u64
      query.row.should eq([998])
    end

    it "visits every entry in order" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session)
      rows.first.should be_true
      list_of_rowids = [rows.rowid]
      while rows.advance
        list_of_rowids << rows.rowid
      end
      list_of_rowids.should eq((1_i64..200_i64).map(&.*(2)))
      entries = HeldCursor.entries(session)
      entries.first.should be_true
      list_of_keys = [entries.record[0]]
      while entries.advance
        list_of_keys << entries.record[0]
      end
      list_of_keys.should eq((1_i64..200_i64).map { |index| 598 + index * 2 })
    end

    it "returns the next entry once when the saved one is gone" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session)
      rows.seek(200_i64)
      entries = HeldCursor.entries(session)
      entries.seek([800_i64] of Grant::SQLiteEngine::Value)
      {rows, entries}.each(&.save_position)
      HeldCursor.write(session, "DELETE FROM t WHERE id = 200")
      rows.advance.should be_true
      rows.rowid.should eq(202)
      rows.advance.should be_true
      rows.rowid.should eq(204)
      entries.advance.should be_true
      entries.record.should eq([802, 198])
      entries.advance.should be_true
      entries.record.should eq([804, 196])
    end

    context "at the boundary of the last entry" do
      it "reaches it from the one before" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(398_i64)
        rows.save_position
        rows.advance.should be_true
        rows.rowid.should eq(400)
      end
    end

    context "just past the boundary of the last entry" do
      it "ends, also when a write took the saved entry" do
        session = HeldCursor.session
        rows = HeldCursor.rows(session)
        rows.seek(400_i64)
        entries = HeldCursor.entries(session)
        entries.seek([998_i64] of Grant::SQLiteEngine::Value)
        {rows, entries}.each(&.save_position)
        HeldCursor.write(session, "DELETE FROM t WHERE id IN (2, 400)")
        rows.advance.should be_false
        entries.advance.should be_false
        rows.advance.should be_false
      end
    end
  end

  describe "#save_position" do
    it "keeps the entry's key while its pages split" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session)
      rows.seek(200_i64)
      rows.save_position
      rows.valid?.should be_false
      HeldCursor.write(session, "UPDATE t SET b = zeroblob(300)")
      rows.restore_position.should be_true
      rows.rowid.should eq(200)
    end

    it "keeps the next entry through a second write" do
      session = HeldCursor.session
      rows = HeldCursor.rows(session)
      rows.seek(200_i64)
      rows.save_position
      HeldCursor.write(session, "DELETE FROM t WHERE id = 200")
      rows.restore_position.should be_false
      rows.save_position
      rows.saved?.should be_true
      HeldCursor.write(session, "DELETE FROM t WHERE id = 206")
      rows.advance.should be_true
      rows.rowid.should eq(202)
    end

    it "lets a paused query go on" do
      session = HeldCursor.session
      query = HeldCursor.paused(session)
      query.save_position
      HeldCursor.write(session, "DELETE FROM t WHERE id < 100")
      query.step.should be_true
      query.row.should eq([100])
    end

    context "at the boundary of the first and the last entry" do
      it "saves both" do
        rows = HeldCursor.rows(HeldCursor.session)
        [2_i64, 400_i64].each do |rowid|
          rows.seek(rowid)
          rows.save_position
          rows.restore_position.should be_true
          rows.rowid.should eq(rowid)
        end
      end
    end

    context "just past the boundary of the last entry" do
      it "has nothing to save" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(401_i64)
        rows.save_position
        rows.saved?.should be_false
      end
    end
  end

  describe "#saved?" do
    it "is true from a save to the next restore" do
      rows = HeldCursor.rows(HeldCursor.session)
      rows.seek(200_i64)
      rows.saved?.should be_false
      rows.save_position
      rows.saved?.should be_true
      rows.restore_position
      rows.saved?.should be_false
    end

    context "at the boundary of an aborted place" do
      it "stays true" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(200_i64)
        rows.save_position
        rows.abort_position
        rows.saved?.should be_true
      end
    end

    context "just past the boundary, once the place is forgotten" do
      it "is false" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(200_i64)
        rows.save_position
        rows.forget_position
        rows.saved?.should be_false
      end
    end
  end

  describe "#restore_position" do
    it "finds the saved entry again" do
      session = HeldCursor.session
      entries = HeldCursor.entries(session)
      entries.seek([800_i64] of Grant::SQLiteEngine::Value)
      entries.save_position
      HeldCursor.write(session, "DELETE FROM t WHERE id > 200")
      entries.restore_position.should be_true
      entries.record.should eq([800, 200])
    end

    context "at the boundary of a cursor that was not saved" do
      it "leaves it where it is" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(200_i64)
        rows.restore_position.should be_true
        rows.rowid.should eq(200)
      end
    end

    context "just past the boundary, once the entry is gone" do
      it "is false and off every entry until the next advance" do
        session = HeldCursor.session
        rows = HeldCursor.rows(session)
        rows.seek(200_i64)
        rows.save_position
        HeldCursor.write(session, "DELETE FROM t WHERE id = 200")
        rows.restore_position.should be_false
        rows.valid?.should be_false
      end
    end
  end

  describe "#abort_position" do
    it "makes a saved cursor fail when it is used" do
      rows = HeldCursor.rows(HeldCursor.session)
      rows.seek(200_i64)
      rows.save_position
      rows.abort_position
      error = expect_raises(Grant::SQLiteEngine::SQLError, "abort due to ROLLBACK") { rows.advance }
      error.result_code.should eq(4)
      error.extended_result_code.should eq(516)
    end

    context "at the boundary of a cursor that was not saved" do
      it "changes nothing" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(200_i64)
        rows.abort_position
        rows.advance.should be_true
        rows.rowid.should eq(202)
      end
    end

    context "just past the boundary, on a second restore" do
      it "fails again" do
        rows = HeldCursor.rows(HeldCursor.session)
        rows.seek(200_i64)
        rows.save_position
        rows.abort_position
        2.times do
          expect_raises(Grant::SQLiteEngine::SQLError, "abort due to ROLLBACK") { rows.restore_position }
        end
      end
    end
  end

  # The table scan, rowid lookup, rowid range and index lookup sources.
  describe "#open" do
    it "keeps an equality prefix, the requested end of a range and the complete tie order" do
      session = HeldCursor.session
      HeldCursor.write(session, "CREATE TABLE p(a, b)")
      HeldCursor.write(session, "CREATE INDEX ab ON p(a, b)")
      HeldCursor.write(session, "INSERT INTO p VALUES(0, 42), (1, 3), (1, 5), (1, 5), (1, 7), (2, 1)")
      HeldCursor.all(session, "SELECT rowid FROM p WHERE a=1 AND b>3 AND b<=5 ORDER BY b DESC, rowid DESC").should eq([[4], [3]])
      HeldCursor.all(session, "SELECT rowid FROM p WHERE a=1 ORDER BY b DESC, rowid ASC").should eq([[5], [3], [4], [2]])
      HeldCursor.all(session, "SELECT id FROM t WHERE id IN (2, 4, 6) ORDER BY id DESC").should eq([[6], [4], [2]])
    end

    it "starts each source on its first row" do
      session = HeldCursor.session
      HeldCursor.all(session, "SELECT id FROM t").size.should eq(200)
      HeldCursor.all(session, "SELECT id FROM t WHERE id IN (4, 2, 3)").should eq([[2], [4]])
      HeldCursor.all(session, "SELECT id FROM t WHERE id > 395").should eq([[396], [398], [400]])
      HeldCursor.all(session, "SELECT id FROM t INDEXED BY tb WHERE b >= 996").should eq([[4], [2]])
    end

    it "opens again for every outer row" do
      session = HeldCursor.session
      HeldCursor.all(session, "SELECT a.id, c.id FROM t a CROSS JOIN t c WHERE a.id < 5 AND c.id < 5").should eq([[2, 2], [2, 4], [4, 2], [4, 4]])
    end

    context "at the boundary of the last row" do
      it "gives that row alone" do
        session = HeldCursor.session
        ["id = 400", "id >= 400", "b = 600"].each do |where|
          HeldCursor.all(session, "SELECT id FROM t WHERE #{where}").should eq([[400]])
        end
      end
    end

    context "just past the boundary of the last row" do
      it "gives none" do
        session = HeldCursor.session
        ["id = 401", "id > 400", "b = 599"].each do |where|
          HeldCursor.all(session, "SELECT id FROM t WHERE #{where}").should be_empty
        end
      end
    end
  end

  describe "#compile" do
    it "reverses an index with descending keys for ascending results" do
      session = HeldCursor.session
      HeldCursor.write(session, "CREATE INDEX rev ON t(b DESC)")
      HeldCursor.all(session, "SELECT b FROM t INDEXED BY rev ORDER BY b LIMIT 2").should eq([[600], [602]])
    end

    context "at the boundary of a matching collation" do
      it "uses the term's direction with an explicit binary collation" do
        HeldCursor.all(HeldCursor.session, "SELECT b FROM t ORDER BY b COLLATE BINARY DESC LIMIT 1").should eq([[998]])
      end
    end

    context "just past the boundary of the result columns" do
      it "rejects an absent ordering column" do
        expect_raises(Grant::SQLiteEngine::SQLError, "no such column: missing") do
          HeldCursor.session.prepare("SELECT b FROM t ORDER BY missing DESC")
        end
      end
    end
  end

  describe "#compile_plan" do
    it "fills a new table in reverse index order" do
      session = HeldCursor.session
      HeldCursor.write(session, "CREATE TABLE copy AS SELECT b FROM t ORDER BY b DESC LIMIT 2")
      HeldCursor.all(session, "SELECT b FROM copy ORDER BY rowid").should eq([[998], [996]])
    end

    context "at the boundary of one matching row" do
      it "copies the endpoint" do
        session = HeldCursor.session
        HeldCursor.write(session, "CREATE TABLE copy AS SELECT b FROM t WHERE b>=998 ORDER BY b DESC")
        HeldCursor.all(session, "SELECT b FROM copy").should eq([[998]])
      end
    end

    context "just past the boundary of the index" do
      it "copies nothing" do
        session = HeldCursor.session
        HeldCursor.write(session, "CREATE TABLE copy AS SELECT b FROM t WHERE b>998 ORDER BY b DESC")
        HeldCursor.all(session, "SELECT b FROM copy").should be_empty
      end
    end
  end

  describe "#view_plan" do
    it "keeps the columns of a view in reverse index order for its trigger" do
      session = HeldCursor.session
      HeldCursor.write(session, "CREATE VIEW v AS SELECT b FROM t ORDER BY b DESC LIMIT 1")
      HeldCursor.write(session, "CREATE TABLE seen(b)")
      HeldCursor.write(session, "CREATE TRIGGER remember INSTEAD OF DELETE ON v BEGIN INSERT INTO seen VALUES(OLD.b); END")
      HeldCursor.write(session, "DELETE FROM v")
      HeldCursor.all(session, "SELECT b FROM seen").should eq([[998]])
    end

    context "at the boundary of the last key" do
      it "keeps the view's one column" do
        session = HeldCursor.session
        HeldCursor.write(session, "CREATE VIEW v AS SELECT b FROM t WHERE b=998 ORDER BY b DESC")
        view = session.view("v") || raise "missing view"
        Grant::SQLiteEngine::Query::Compiler.new(session).view_plan(view).list_of_column_names.should eq(["b"])
      end
    end

    context "just past the boundary of the view's table" do
      it "reports the missing table" do
        session = HeldCursor.session
        HeldCursor.write(session, "CREATE VIEW v AS SELECT b FROM gone ORDER BY b DESC")
        view = session.view("v") || raise "missing view"
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") do
          Grant::SQLiteEngine::Query::Compiler.new(session).view_plan(view)
        end
      end
    end
  end

  describe "#begin_transaction" do
    it "leaves an earlier schema change out of the transaction" do
      session = HeldCursor.session
      HeldCursor.write(session, "CREATE TABLE n(x)")
      session.begin_transaction
      query = HeldCursor.paused(session)
      HeldCursor.write(session, "DELETE FROM t WHERE id > 100")
      session.rollback_transaction
      query.step.should be_true
      query.row.should eq([4])
    end

    context "at the boundary of the transaction before" do
      it "begins once that one has ended" do
        session = HeldCursor.session
        session.begin_transaction
        session.commit_transaction
        session.begin_transaction
        session.in_transaction?.should be_true
      end
    end

    context "just past the boundary, inside a transaction" do
      it "is refused" do
        session = HeldCursor.session
        session.begin_transaction
        expect_raises(Grant::SQLiteEngine::SQLError, "cannot start a transaction within a transaction") { session.begin_transaction }
      end
    end
  end

  describe "#rollback_transaction" do
    it "ends a paused query after a schema change" do
      session = HeldCursor.session
      session.begin_transaction
      query = HeldCursor.paused(session)
      HeldCursor.write(session, "CREATE TABLE n(x)")
      session.rollback_transaction
      expect_raises(Grant::SQLiteEngine::SQLError, "abort due to ROLLBACK") { query.step }
    end

    context "at the boundary of a transaction without a schema change" do
      it "lets the paused query go on over the old rows" do
        session = HeldCursor.session
        session.begin_transaction
        query = HeldCursor.paused(session)
        HeldCursor.write(session, "DELETE FROM t")
        session.rollback_transaction
        query.step.should be_true
        query.row.should eq([4])
      end
    end

    context "just past the boundary, with no transaction open" do
      it "is refused" do
        session = HeldCursor.session
        expect_raises(Grant::SQLiteEngine::SQLError, "cannot rollback - no transaction is active") { session.rollback_transaction }
      end
    end
  end

  describe "#rollback_to" do
    it "ends a paused query after a schema change" do
      session = HeldCursor.session
      session.savepoint("s")
      query = HeldCursor.paused(session)
      HeldCursor.write(session, "CREATE TABLE n(x)")
      session.rollback_to("s")
      expect_raises(Grant::SQLiteEngine::SQLError, "abort due to ROLLBACK") { query.step }
    end

    context "at the boundary of a savepoint without a schema change" do
      it "lets the paused query go on over the old rows" do
        session = HeldCursor.session
        session.savepoint("s")
        query = HeldCursor.paused(session)
        HeldCursor.write(session, "DELETE FROM t")
        session.rollback_to("s")
        query.step.should be_true
        query.row.should eq([4])
      end
    end

    context "just past the boundary, after the savepoint is released" do
      it "is refused" do
        session = HeldCursor.session
        session.savepoint("s")
        session.release("s")
        expect_raises(Grant::SQLiteEngine::SQLError, "no such savepoint: s") { session.rollback_to("s") }
      end
    end
  end
end
