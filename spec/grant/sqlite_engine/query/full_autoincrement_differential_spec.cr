require "../../../support/sqlite_engine/two_file_scenarios"

# SQLITE_FULL from OP_NewRowid (#391). Keep one connection through the
# failure, the attempted COMMIT or RELEASE, and the next transaction.
private module FullAutoincrementDifferentialSpec
  alias Engine = Grant::SQLite3::Engine

  TABLE   = "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v)"
  UNIQUE  = "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)"
  LAST    = "INSERT INTO t VALUES(9223372036854775807, 'last')"
  ROOM    = "INSERT INTO t VALUES(9223372036854775806, 'seed')"
  ONE     = "INSERT INTO t(v) VALUES('one more')"
  TWO     = "INSERT INTO t(v) VALUES('last'), ('one more')"
  EARLIER = "INSERT INTO log VALUES('earlier statement')"
  LOG     = "SELECT x FROM log ORDER BY rowid"
  LOOK    = [LOG, "SELECT id, v FROM t ORDER BY id", "SELECT seq FROM sqlite_sequence WHERE name = 't'"]
  REUSE   = ["INSERT INTO log VALUES('next')", "BEGIN IMMEDIATE", "INSERT INTO log VALUES('fresh')", "END", LOG]
  FULL    = "13 database or disk is full []"

  def self.answers(engine : Engine, list_of_statements : Array(String), attached : Bool) : Array(String)
    directory = File.tempname("full-table")
    Dir.mkdir_p(directory)
    begin
      code, database = engine.open(File.join(directory, "main.db"))
      code.should eq(Engine::OK_CODE)
      begin
        if attached
          TwoFileScenarios.run(database, "ATTACH '#{File.join(directory, "aux.db")}' AS aux").should eq("101 []")
        end
        list_of_statements.map { |sql| "#{sql} -> #{TwoFileScenarios.run(database, sql)}" }
      ensure
        database.close.should eq(Engine::OK_CODE)
      end
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  def self.compare(list_of_statements : Array(String), attached : Bool = false) : Array(String)
    pending!(SQLiteEngineReferenceLibrary.pending_reason("Comparing SQLITE_FULL rollback")) unless SQLiteEngineReferenceLibrary.linked?
    expected = answers(Engine::LibSQLite3Engine.new, list_of_statements, attached)
    actual = answers(Engine::GrantEngine.new, list_of_statements, attached)
    actual.zip?(expected).reject { |grant, reference| grant == reference }.should be_empty
    actual.should eq(expected)
    actual
  end

  COMMITTED   = "COMMIT -> 101 []"
  ROLLED_BACK = "COMMIT -> 1 cannot commit - no transaction is active []"

  def self.outcomes(setup : Array(String), statement : String, savepoint : Bool = false, attached : Bool = false, look : Array(String) = LOOK) : Array(String)
    opening = savepoint ? "SAVEPOINT s" : "BEGIN"
    closing = savepoint ? "RELEASE s" : "COMMIT"
    before = setup + ["CREATE TABLE log(x)", opening, EARLIER]
    if attached
      before << "INSERT INTO aux.previous VALUES(1)"
      look = LOOK + ["SELECT x FROM aux.previous", "SELECT id, v FROM aux.target ORDER BY id", "SELECT seq FROM aux.sqlite_sequence"]
    end
    list = compare(before + [statement, "SELECT changes()"] + look + [closing] + look + REUSE + ["PRAGMA integrity_check"], attached)
    list.should contain(%(PRAGMA integrity_check -> 101 ["ok"]))
    list.should contain("#{EARLIER} -> 101 []")
    list.should contain("#{statement} -> #{FULL}")
    list.should contain("SELECT changes() -> 101 [\"0\"]")
    journal = list.includes?("#{closing} -> 101 []")
    list.should contain("#{LOG} -> 101 #{journal ? %(["earlier statement"]) : "[]"}")
    list.should contain("BEGIN IMMEDIATE -> 101 []")
    list.should contain("END -> 101 []")
    rows = journal ? %(["earlier statement", "next", "fresh"]) : %(["next", "fresh"])
    list.should contain("#{LOG} -> 101 #{rows}")
    list
  end

  enum WalkWrite : UInt8
    OneRow
    Pair
    InsertSelect
    OneRowReturning
    PairReturning
    AfterInsert
    AfterUpdate
    AfterDelete
    InsteadOfView
  end

  enum WalkTable : UInt8
    Plain
    Unique
  end

  enum WalkConflict : UInt8
    None
    OrAbort
    OrIgnore
    OrFail
    OrReplace
    OrRollback
    DoNothing
    DoUpdate
  end

  enum WalkOpening : UInt8
    Autocommit
    Begin
    Savepoint
    BeginSavepoint
  end

  enum WalkRoom : UInt8
    Full
    OneSlot
  end

  enum WalkFile : UInt8
    Main
    Attached
  end

  record WalkCell,
    write : WalkWrite,
    table : WalkTable,
    conflict : WalkConflict,
    opening : WalkOpening,
    room : WalkRoom,
    file : WalkFile do
    def label : String
      "#{write.to_s.underscore}, #{table.to_s.underscore}, #{conflict.to_s.underscore}, #{opening.to_s.underscore}, #{room.to_s.underscore}, #{file.to_s.underscore}"
    end

    # SQLite's sqlite3UpsertAnalyzeTarget requires a PRIMARY KEY or UNIQUE index
    # matching the ON CONFLICT(v) target, which the plain table lacks.
    def unexpressible_sql? : Bool
      table.plain? && (conflict.do_nothing? || conflict.do_update?)
    end

    # Excluded from this walk: views in attached databases are outside #391.
    def attached_view_trigger? : Bool
      write.instead_of_view? && file.attached?
    end

    def schema : String
      file.main? ? "main" : "aux"
    end

    def uses_source? : Bool
      write.after_insert? || write.after_update? || write.after_delete?
    end

    def single_row? : Bool
      write.one_row? || write.one_row_returning? || uses_source? || write.instead_of_view?
    end

    def succeeds? : Bool
      room.one_slot? && single_row?
    end

    def seed_row : String
      room.full? ? %(101 ["9223372036854775807|last"]) : %(101 ["9223372036854775806|seed"])
    end

    def seed_seq : String
      room.full? ? %(101 ["9223372036854775807"]) : %(101 ["9223372036854775806"])
    end

    private def or_clause : String
      case conflict
      when .or_abort?    then "OR ABORT "
      when .or_ignore?   then "OR IGNORE "
      when .or_fail?     then "OR FAIL "
      when .or_replace?  then "OR REPLACE "
      when .or_rollback? then "OR ROLLBACK "
      else                    ""
      end
    end

    private def upsert_clause : String
      case conflict
      when .do_nothing? then " ON CONFLICT(v) DO NOTHING"
      when .do_update?  then " ON CONFLICT(v) DO UPDATE SET v = excluded.v"
      else                   ""
      end
    end

    private def insert_sql(target : String, values : String, returning : Bool = false) : String
      "INSERT #{or_clause}INTO #{target}(v) #{values}#{upsert_clause}#{returning ? " RETURNING id" : ""}"
    end

    def setup_statements : Array(String)
      table_sql = table.plain? ? "CREATE TABLE #{schema}.t(id INTEGER PRIMARY KEY AUTOINCREMENT, v)" : "CREATE TABLE #{schema}.t(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)"
      seed_sql = room.full? ? "INSERT INTO #{schema}.t VALUES(9223372036854775807, 'last')" : "INSERT INTO #{schema}.t VALUES(9223372036854775806, 'seed')"
      list = ["CREATE TABLE main.log(x)", "CREATE TABLE aux.log(x)", table_sql, seed_sql]
      case write
      when .after_insert?
        list << "CREATE TABLE #{schema}.source(a)"
        list << "INSERT INTO #{schema}.source VALUES(1)"
        list << "CREATE TRIGGER #{schema}.fill AFTER INSERT ON source BEGIN #{insert_sql("t", "VALUES('one')")}; END"
      when .after_update?
        list << "CREATE TABLE #{schema}.source(a)"
        list << "INSERT INTO #{schema}.source VALUES(1)"
        list << "CREATE TRIGGER #{schema}.fill AFTER UPDATE ON source BEGIN #{insert_sql("t", "VALUES('one')")}; END"
      when .after_delete?
        list << "CREATE TABLE #{schema}.source(a)"
        list << "INSERT INTO #{schema}.source VALUES(1)"
        list << "CREATE TRIGGER #{schema}.fill AFTER DELETE ON source BEGIN #{insert_sql("t", "VALUES('one')")}; END"
      when .instead_of_view?
        list << "CREATE VIEW #{schema}.target AS SELECT v FROM t"
        list << "CREATE TRIGGER #{schema}.fill INSTEAD OF INSERT ON target BEGIN #{insert_sql("t", "VALUES('one')")}; END"
      end
      list
    end

    def opening_statements : Array(String)
      earlier = ["INSERT INTO main.log VALUES('earlier main')", "INSERT INTO aux.log VALUES('earlier aux')"]
      case opening
      when .autocommit?      then earlier
      when .begin?           then ["BEGIN"] + earlier
      when .savepoint?       then ["SAVEPOINT s"] + earlier
      when .begin_savepoint? then ["BEGIN"] + earlier + ["SAVEPOINT inner_point"]
      else                        earlier
      end
    end

    def write_statement : String
      target = "#{schema}.t"
      case write
      when .one_row?           then insert_sql(target, "VALUES('one')")
      when .pair?              then insert_sql(target, "VALUES('one'), ('two')")
      when .insert_select?     then insert_sql(target, "SELECT v FROM (SELECT 'one' AS v UNION ALL SELECT 'two' AS v) WHERE 1")
      when .one_row_returning? then insert_sql(target, "VALUES('one')", returning: true)
      when .pair_returning?    then insert_sql(target, "VALUES('one'), ('two')", returning: true)
      when .after_insert?      then "INSERT INTO #{schema}.source VALUES(2)"
      when .after_update?      then "UPDATE #{schema}.source SET a = 2"
      when .after_delete?      then "DELETE FROM #{schema}.source"
      when .instead_of_view?   then "INSERT INTO #{schema}.target VALUES('one')"
      else                          raise "unexpected write kind: #{write}"
      end
    end

    def inspect_statements : Array(String)
      list = [
        "SELECT x FROM main.log ORDER BY rowid",
        "SELECT x FROM aux.log ORDER BY rowid",
        "SELECT id, v FROM #{schema}.t ORDER BY id",
        "SELECT seq FROM #{schema}.sqlite_sequence WHERE name = 't'",
      ]
      list << "SELECT a FROM #{schema}.source ORDER BY a" if uses_source?
      list
    end

    def closing_statements : Array(String)
      case opening
      when .autocommit?      then [] of String
      when .begin?           then ["COMMIT"]
      when .savepoint?       then ["RELEASE s"]
      when .begin_savepoint? then ["RELEASE inner_point", "COMMIT"]
      else                        [] of String
      end
    end

    def reuse_statements : Array(String)
      [
        "BEGIN IMMEDIATE",
        "INSERT INTO main.log VALUES('fresh main')",
        "INSERT INTO aux.log VALUES('fresh aux')",
        "COMMIT",
        "SELECT x FROM main.log ORDER BY rowid",
        "SELECT x FROM aux.log ORDER BY rowid",
      ]
    end
  end

  record WalkAnswers,
    setup : Array(String),
    opening : Array(String),
    write : String,
    changes : String,
    before_close : Array(String),
    closing : Array(String),
    after_close : Array(String),
    reuse : Array(String)

  def self.run_cell(engine : Engine, cell : WalkCell) : WalkAnswers
    code, database = engine.open(":memory:")
    code.should eq(Engine::OK_CODE)
    begin
      TwoFileScenarios.run(database, "ATTACH ':memory:' AS aux").should eq("101 []")
      setup = cell.setup_statements.map { |sql| TwoFileScenarios.run(database, sql) }
      opening = cell.opening_statements.map { |sql| TwoFileScenarios.run(database, sql) }
      write = TwoFileScenarios.run(database, cell.write_statement)
      changes = TwoFileScenarios.run(database, "SELECT changes()")
      inspect = cell.inspect_statements
      before_close = inspect.map { |sql| TwoFileScenarios.run(database, sql) }
      closing = cell.closing_statements.map { |sql| TwoFileScenarios.run(database, sql) }
      after_close = inspect.map { |sql| TwoFileScenarios.run(database, sql) }
      reuse = cell.reuse_statements.map { |sql| TwoFileScenarios.run(database, sql) }
      WalkAnswers.new(setup, opening, write, changes, before_close, closing, after_close, reuse)
    ensure
      database.close.should eq(Engine::OK_CODE)
    end
  end

  def self.check_cell(cell : WalkCell, reference : WalkAnswers, grant : WalkAnswers, failures : Array(String)) : Bool
    if grant.setup != reference.setup || grant.opening != reference.opening
      failures << "setup or opening differs: #{cell.label} (grant setup=#{grant.setup}, ref setup=#{reference.setup})"
      return false
    end

    expected_write = if cell.succeeds?
                       cell.write.one_row_returning? ? %(101 ["9223372036854775807"]) : "101 []"
                     else
                       FULL
                     end
    unless grant.write == reference.write && grant.write == expected_write && (!cell.succeeds? || grant.changes == reference.changes)
      failures << "the write says the database is full: #{cell.label}"
    end

    unless cell.opening.autocommit?
      unless grant.closing == reference.closing
        failures << "the end of the transaction answers as in SQLite: #{cell.label}"
      end
    end

    unless grant.before_close == reference.before_close && grant.after_close == reference.after_close
      failures << "the stored rows of both files are SQLite's: #{cell.label}"
    end

    unless cell.succeeds?
      before_ok = grant.before_close[2] == cell.seed_row &&
                  grant.before_close[3] == cell.seed_seq &&
                  (!cell.uses_source? || grant.before_close[4] == %(101 ["1"]))
      after_ok = grant.after_close[2] == cell.seed_row &&
                 grant.after_close[3] == cell.seed_seq &&
                 (!cell.uses_source? || grant.after_close[4] == %(101 ["1"]))
      changes_ok = grant.changes == %(101 ["0"]) && grant.changes == reference.changes
      unless before_ok && after_ok && changes_ok
        failures << "nothing of the failed write is kept: #{cell.label}"
      end
    end

    stayed_open = cell.opening.autocommit? || reference.closing.all? { |answer| answer == "101 []" }
    expected_main_log = stayed_open ? %(101 ["earlier main"]) : "101 []"
    expected_aux_log = stayed_open ? %(101 ["earlier aux"]) : "101 []"
    unless cell.opening.autocommit?
      grant_open = grant.closing.all? { |answer| answer == "101 []" }
      logs_ok = grant.before_close[0] == expected_main_log &&
                grant.before_close[1] == expected_aux_log &&
                grant.after_close[0] == expected_main_log &&
                grant.after_close[1] == expected_aux_log
      unless grant_open == stayed_open && logs_ok
        failures << "earlier work is kept only when the transaction stays open: #{cell.label}"
      end
    end

    expected_final_main = stayed_open ? %(101 ["earlier main", "fresh main"]) : %(101 ["fresh main"])
    expected_final_aux = stayed_open ? %(101 ["earlier aux", "fresh aux"]) : %(101 ["fresh aux"])
    reuse_ok = grant.reuse == reference.reuse &&
               grant.reuse[0] == "101 []" &&
               grant.reuse[1] == "101 []" &&
               grant.reuse[2] == "101 []" &&
               grant.reuse[3] == "101 []" &&
               grant.reuse[4] == expected_final_main &&
               grant.reuse[5] == expected_final_aux
    unless reuse_ok
      failures << "the same connection starts and saves a new transaction: #{cell.label}"
    end

    stayed_open
  end
end

private alias FullTable = FullAutoincrementDifferentialSpec

describe Grant::SQLiteEngine::Database do
  describe "#next_rowid" do
    plain = [FullTable::TABLE, FullTable::LAST]
    unique = [FullTable::UNIQUE, FullTable::ROOM]

    it "rolls back BEGIN and the earlier statement on a full AUTOINCREMENT table" do
      FullTable.outcomes(plain, FullTable::ONE).should contain(FullTable::ROLLED_BACK)
    end

    it "allocates under one MiB to reject the row and roll back a small transaction" do
      code, database = FullTable::Engine::GrantEngine.new.open(":memory:")
      code.should eq(FullTable::Engine::OK_CODE)
      begin
        (plain + ["CREATE TABLE log(x)", "BEGIN", FullTable::EARLIER]).each do |sql|
          TwoFileScenarios.run(database, sql).should eq("101 []")
        end
        before = GC.stats.total_bytes
        answer = TwoFileScenarios.run(database, FullTable::ONE)
        (GC.stats.total_bytes - before).should be < 1_048_576_u64
        answer.should eq(FullTable::FULL)
        TwoFileScenarios.run(database, "BEGIN").should eq("101 []")
        TwoFileScenarios.run(database, "ROLLBACK").should eq("101 []")
      ensure
        database.close.should eq(FullTable::Engine::OK_CODE)
      end
    end

    context "at the boundary: the last automatic key still fits" do
      it "allocates the first and last keys, refuses the next, and accepts an explicit unused key" do
        list = FullTable.compare([FullTable::TABLE, "INSERT INTO t DEFAULT VALUES", FullTable::ROOM,
                                  "INSERT INTO t(v) VALUES('last')", FullTable::ONE, "BEGIN", "INSERT INTO t VALUES(2, 'explicit')",
                                  "COMMIT", "SELECT id FROM t ORDER BY id"])
        list.should contain("#{FullTable::ONE} -> #{FullTable::FULL}")
        list.should contain(%(SELECT id FROM t ORDER BY id -> 101 ["1", "2", "9223372036854775806", "9223372036854775807"]))
      end
    end

    context "just past the boundary: an omitted or NULL key needs another rowid" do
      it "reports a full database at the statement floor even with an empty tree" do
        database = Grant::SQLiteEngine::Database.open(":memory:", read_write: true, file_system: Grant::SQLiteEngine::MemoryFileSystem.new)
        begin
          database.create_table(FullTable::TABLE)
          database.transaction do |writer|
            layout = writer.write_layout("t")
            writer.next_rowid(layout).should eq(1_i64)
            writer.next_rowid(layout, 0_i64).should eq(1_i64)
            writer.next_rowid(layout, -1_i64).should eq(1_i64)
            writer.next_rowid(layout, Int64::MAX - 1_i64).should eq(Int64::MAX)
            expect_raises(Grant::SQLiteEngine::DatabaseFull, "database or disk is full") do
              writer.next_rowid(layout, Int64::MAX)
            end
          end
        ensure
          database.close
        end
      end

      it "reports a full database with and without a statement floor once the last rowid is stored" do
        database = Grant::SQLiteEngine::Database.open(":memory:", read_write: true, file_system: Grant::SQLiteEngine::MemoryFileSystem.new)
        begin
          database.create_table(FullTable::TABLE)
          database.transaction do |writer|
            writer.insert("t", Int64::MAX - 1_i64, [nil, "room"] of Grant::SQLiteEngine::Value)
            layout = writer.write_layout("t")
            {nil, 0_i64}.each { |floor| writer.next_rowid(layout, floor).should eq(Int64::MAX) }
            writer.insert("t", Int64::MAX, [nil, "last"] of Grant::SQLiteEngine::Value)
            {nil, 0_i64}.each do |floor|
              expect_raises(Grant::SQLiteEngine::DatabaseFull, "database or disk is full") do
                writer.next_rowid(layout, floor)
              end
            end
          end
        ensure
          database.close
        end
      end

      it "closes the outer SAVEPOINT" do
        FullTable.outcomes(plain, FullTable::ONE, savepoint: true).should contain("RELEASE s -> 1 no such savepoint: s []")
      end

      it "closes a nested savepoint and BEGIN together" do
        list = FullTable.compare(plain + ["CREATE TABLE log(x)", "BEGIN", FullTable::EARLIER, "SAVEPOINT inner_point",
                                          FullTable::ONE, "RELEASE inner_point", "COMMIT", FullTable::LOG])
        list.should contain("RELEASE inner_point -> 1 no such savepoint: inner_point []")
        list.should contain("COMMIT -> 1 cannot commit - no transaction is active []")
        list.should contain("#{FullTable::LOG} -> 101 []")
      end

      it "honors the sequence even after deleting the last row" do
        FullTable.outcomes(plain + ["DELETE FROM t"], "INSERT INTO t VALUES(NULL, 'more')").should contain(FullTable::ROLLED_BACK)
      end

      it "discards a partial pair without an ABORT check" do
        FullTable.outcomes([FullTable::TABLE, FullTable::ROOM], FullTable::TWO).should contain(FullTable::ROLLED_BACK)
      end

      it "undoes only the pair with a UNIQUE check in BEGIN and SAVEPOINT" do
        FullTable.outcomes(unique, FullTable::TWO).should contain(FullTable::COMMITTED)
        FullTable.outcomes(unique, FullTable::TWO, savepoint: true).should contain("RELEASE s -> 101 []")
      end

      it "requires multiple writes as well as a UNIQUE check" do
        full = [FullTable::UNIQUE, FullTable::LAST]
        FullTable.outcomes(full, FullTable::ONE).should contain(FullTable::ROLLED_BACK)
        FullTable.outcomes(full, FullTable::TWO).should contain(FullTable::COMMITTED)
        FullTable.outcomes(full, "#{FullTable::ONE} RETURNING id").should contain(FullTable::COMMITTED)
        FullTable.outcomes(full, "INSERT INTO t(v) SELECT 'more'").should contain(FullTable::COMMITTED)
      end

      {"IGNORE", "FAIL", "REPLACE", "ROLLBACK"}.each do |action|
        it "rolls back the transaction for OR #{action} with no ABORT check" do
          FullTable.outcomes(unique, "INSERT OR #{action} INTO t(v) VALUES('last'), ('more')").should contain(FullTable::ROLLED_BACK)
        end
      end

      {"#{FullTable::TWO} RETURNING id", "INSERT INTO t(v) SELECT 'last' UNION ALL SELECT 'more'"}.each do |sql|
        it "needs both flags for #{sql}" do
          FullTable.outcomes([FullTable::TABLE, FullTable::ROOM], sql).should contain(FullTable::ROLLED_BACK)
          FullTable.outcomes(unique, sql).should contain(FullTable::COMMITTED)
        end
      end

      it "counts the ABORT check of an UPSERT update, while DO NOTHING has none" do
        FullTable.outcomes(unique, "#{FullTable::TWO} ON CONFLICT(v) DO NOTHING").should contain(FullTable::ROLLED_BACK)
        FullTable.outcomes(unique, "#{FullTable::TWO} ON CONFLICT(v) DO UPDATE SET v = excluded.v").should contain(FullTable::COMMITTED)
      end

      {"INSERT" => "INSERT INTO source VALUES(2)", "UPDATE" => "UPDATE source SET a = 2", "DELETE" => "DELETE FROM source"}.each do |event, sql|
        it "uses the outer #{event} journal when a trigger reaches the limit" do
          trigger = ["CREATE TABLE source(a)", "INSERT INTO source VALUES(1)",
                     "CREATE TRIGGER fill AFTER #{event} ON source BEGIN #{FullTable::ONE}; END"]
          look = FullTable::LOOK + ["SELECT a FROM source ORDER BY a"]
          FullTable.outcomes(plain + trigger, sql, look: look).should contain(FullTable::ROLLED_BACK)
          FullTable.outcomes([FullTable::UNIQUE, FullTable::LAST] + trigger, sql, look: look).should contain(FullTable::COMMITTED)
        end
      end

      it "uses the view write's journal for an INSTEAD OF trigger" do
        trigger = ["CREATE VIEW target AS SELECT v FROM t",
                   "CREATE TRIGGER fill INSTEAD OF INSERT ON target BEGIN #{FullTable::ONE}; END"]
        FullTable.outcomes(plain + trigger, "INSERT INTO target VALUES('more')").should contain(FullTable::ROLLED_BACK)
        FullTable.outcomes([FullTable::UNIQUE, FullTable::LAST] + trigger, "INSERT INTO target VALUES('more')").should contain(FullTable::COMMITTED)
      end

      it "rolls back main and the attached file to the same point" do
        setup = plain + ["CREATE TABLE aux.previous(x)", "CREATE TABLE aux.target(id INTEGER PRIMARY KEY AUTOINCREMENT, v UNIQUE)",
                         "INSERT INTO aux.target VALUES(9223372036854775806, 'seed')"]
        FullTable.outcomes(setup, "INSERT INTO aux.target(v) VALUES('last'), ('more')", attached: true).should contain(FullTable::COMMITTED)
        FullTable.outcomes(setup, "INSERT OR IGNORE INTO aux.target(v) VALUES('last'), ('more')", attached: true).should contain(FullTable::ROLLED_BACK)
      end

      it "walks every combination of write, table, conflict rule, opening, room and file" do
        pending!(SQLiteEngineReferenceLibrary.pending_reason("Walking all SQLITE_FULL rollback combinations")) unless SQLiteEngineReferenceLibrary.linked?
        reference_engine = FullTable::Engine::LibSQLite3Engine.new
        grant_engine = FullTable::Engine::GrantEngine.new
        failures = [] of String
        checked = 0_u16
        unexpressible = 0_u16
        excluded_attached_views = 0_u16
        kept_earlier = 0_u16
        undid_earlier = 0_u16

        FullTable::WalkWrite.each do |write|
          FullTable::WalkTable.each do |table|
            FullTable::WalkConflict.each do |conflict|
              FullTable::WalkOpening.each do |opening|
                FullTable::WalkRoom.each do |room|
                  FullTable::WalkFile.each do |file|
                    cell = FullTable::WalkCell.new(write, table, conflict, opening, room, file)
                    if cell.unexpressible_sql?
                      unexpressible += 1_u16
                      next
                    end
                    if cell.attached_view_trigger?
                      excluded_attached_views += 1_u16
                      next
                    end
                    reference = FullTable.run_cell(reference_engine, cell)
                    grant = FullTable.run_cell(grant_engine, cell)
                    stayed_open = FullTable.check_cell(cell, reference, grant, failures)
                    checked += 1_u16
                    if stayed_open
                      kept_earlier += 1_u16
                    else
                      undid_earlier += 1_u16
                    end
                  end
                end
              end
            end
          end
        end

        failures.should be_empty
        unexpressible.should eq(288_u16)
        excluded_attached_views.should eq(112_u16)
        checked.should eq(1904_u16)
        kept_earlier.should eq(1127_u16)
        undid_earlier.should eq(777_u16)
      end
    end
  end
end
