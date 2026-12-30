require "spec"
require "../../../support/sqlite_engine/replace_differential"
require "../../../support/sqlite_engine/row_timing_walk"

# When a write reads and computes its rows: the rules of RowTiming, the facts
# the engine reads from a statement, and what it stores, in every combination
# support/sqlite_engine/row_timing_walk.cr declares.
private module RowTimingFixture
  # 2 tables, 6 facts that are there or not, 3 ways to find the rows.
  UPDATES = 384_u16
  # 2 tables, 4 facts that are there or not.
  INSERTS = 32_u8

  alias Query = Grant::SQLiteEngine::Query
  alias SQL = Grant::SQLiteEngine::SQL

  # The expression *sql*, as the WHERE of a statement.
  def self.where(sql : String) : SQL::Expression
    statement = SQL::Parser.parse("DELETE FROM t WHERE #{sql}")
    raise "expected DELETE" unless statement.is_a?(SQL::Delete)
    statement.where || raise "expected WHERE"
  end

  # What the engine takes *statement* for, an UPDATE that reads t through its
  # own b-tree.
  def self.update_facts(statement : String) : Query::UpdateFact
    engine = RowTimingWalk::Engine.new(["CREATE TABLE t (id INTEGER PRIMARY KEY, a)"])
    engine.update_facts(statement, RowTimingWalk::Path::Table)
  end

  def self.insert_facts(statement : String) : Query::InsertFact
    RowTimingWalk::Engine.new(["CREATE TABLE t (id INTEGER PRIMARY KEY, a)", "CREATE TABLE f (x)"]).insert_facts(statement)
  end

  # Whether an INSERT into t can change other tables once *list_of_statements*
  # have run.
  def self.changes_other_tables?(*list_of_statements : String) : Bool
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    session.prepare("CREATE TABLE t (id INTEGER PRIMARY KEY)").step
    list_of_statements.each { |statement| session.prepare(statement).step }
    Query::RowTimingFacts.changes_other_tables?(session, session.write_table("t") || raise "no table t")
  end
end

private alias Fixture = RowTimingFixture
private alias Walk = RowTimingWalk
private alias Query = Grant::SQLiteEngine::Query

describe RowTimingWalk do
  describe ".check_budget" do
    it "accepts the first case" do
      Walk.check_budget(1_u16, 0_u64).should be_nil
    end

    context "at the boundary: the last UPDATE and the last byte" do
      it "accepts the full walk" do
        Walk.check_budget(Fixture::UPDATES, 2_000_000_000_u64).should be_nil
      end
    end

    context "just past the boundary: a missing or oversized walk" do
      it "refuses an empty case list" do
        expect_raises(Walk::LimitExceeded, "row timing walk has no cases") do
          Walk.list_of_faults(Walk::Engine, [] of Walk::UpdateCase)
        end
      end

      it "refuses the next case" do
        expect_raises(Walk::LimitExceeded, "row timing walk exceeds 384 cases") { Walk.check_budget(385_u16, 0_u64) }
      end

      it "refuses the next byte" do
        expect_raises(Walk::LimitExceeded, "row timing walk exceeds 2 GB") { Walk.check_budget(1_u16, 2_000_000_001_u64) }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowTimingRule do
  describe "#applies_to?" do
    it "is true when a statement has every fact the rule names" do
      rule = Query::RowTiming::INSERT_RULES.first
      rule.applies_to?(Query::InsertFact::All).should be_true
      rule.applies_to?(Query::InsertFact::GivesSeveralRows | Query::InsertFact::FiresTrigger).should be_true
    end

    context "at the boundary: exactly the facts the rule names" do
      it "is true" do
        rule = Query::RowTiming::INSERT_RULES.first
        rule.applies_to?(rule.facts).should be_true
      end
    end

    context "just past the boundary: one of its facts is missing" do
      it "is false" do
        Query::RowTiming::INSERT_RULES.first.applies_to?(Query::InsertFact::FiresTrigger).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowTiming do
  describe ".any?" do
    it "finds a rule with the effect among those that apply" do
      Query::RowTiming.any?(Query::RowTiming::UPDATE_RULES, Query::UpdateFact::ChangesKey, Query::RowTimingEffect::CollectsKeysFirst).should be_true
    end

    context "at the boundary: one rule" do
      it "finds it by its own facts" do
        rule = Query::RowTiming::UPDATE_RULES.last
        Query::RowTiming.any?([rule], rule.facts, rule.effect).should be_true
      end
    end

    context "just past the boundary: the rules that apply have another effect" do
      it "finds none" do
        Query::RowTiming.any?(Query::RowTiming::UPDATE_RULES, Query::UpdateFact::ChangesKey, Query::RowTimingEffect::KeepsFirstValues).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdateTiming do
  describe ".for" do
    it "computes the values as each row is written, in the order of the scan" do
      timing = Query::UpdateTiming.for(Query::UpdateFact::None, 7_u32)
      timing.values.should eq(Query::ValueMoment::WhenTheRowIsWritten)
      timing.order.should eq(Query::ScanOrder.new(7_u32))
    end

    context "at the boundary: every combination of the seven facts" do
      it "finds the rows first when there is one, and keeps the first values only of a FROM" do
        (0_u8..127_u8).each do |bits|
          facts = Query::UpdateFact.new(bits)
          timing = Query::UpdateTiming.for(facts)
          timing.order.should eq(bits == 0 ? Query::ScanOrder.new(nil) : Query::KeyOrder.new)
          timing.values.in_the_first_pass?.should eq(facts.computes_from_join?)
        end
      end

      it "decides every declared case" do
        Walk::UpdateCase.all.size.should eq(Fixture::UPDATES)
        Walk.list_of_undecided_updates.should eq([] of String)
      end
    end

    # A rule that is left out has to change an answer, or it proves nothing.
    context "just past the boundary: one rule is left out" do
      Query::RowTiming::UPDATE_RULES.each do |rule|
        it "misses the rule: #{rule.words}" do
          list_of_faults = Walk.list_of_undecided_updates(broken: rule)
          list_of_faults.should_not be_empty
          list_of_faults.first.should start_with("Without \"#{rule.words}\" ")
        end
      end
    end
  end

  describe "#writes_rows_before_a_failed_where?" do
    it "is true in the order of the scan" do
      Query::UpdateTiming.for(Query::UpdateFact::None).writes_rows_before_a_failed_where?.should be_true
    end

    context "at the boundary: the scanned index does not change" do
      it "is true" do
        Query::UpdateTiming.for(Query::UpdateFact::None, 7_u32).writes_rows_before_a_failed_where?.should be_true
      end
    end

    context "just past the boundary: the scanned index changes" do
      it "is false" do
        Query::UpdateTiming.for(Query::UpdateFact::ChangesScannedIndex, 7_u32).writes_rows_before_a_failed_where?.should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertTiming do
  describe ".for" do
    it "reads a row, inserts it and reads the next" do
      timing = Query::InsertTiming.for(Query::InsertFact::GivesSeveralRows)
      timing.stores_source_first?.should be_false
      timing.keeps_place?.should be_false
    end

    context "at the boundary: every declared case" do
      it "follows the rules" do
        Walk::InsertCase.all.size.should eq(Fixture::INSERTS)
        Walk.list_of_undecided_inserts.should eq([] of String)
      end
    end

    context "just past the boundary: one rule is left out" do
      Query::RowTiming::INSERT_RULES.each do |rule|
        it "misses the rule: #{rule.words}" do
          list_of_faults = Walk.list_of_undecided_inserts(broken: rule)
          list_of_faults.should_not be_empty
          list_of_faults.first.should start_with("Without \"#{rule.words}\" ")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowTimingFacts do
  describe ".of_update" do
    it "reads a fact from the statement" do
      Fixture.update_facts("UPDATE t SET a = 1 WHERE a IN (SELECT 1)").should eq(Query::UpdateFact::WhereHasSubquery)
    end

    context "just past the boundary: a plain UPDATE" do
      it "reads none" do
        Fixture.update_facts("UPDATE t SET a = 1").none?.should be_true
        Fixture.update_facts("UPDATE t SET a = 1").where_has_subquery?.should be_false
      end
    end

    context "at the boundary: every combination" do
      it "reads the declared facts" do
        list_of_faults = Walk::UpdateCase.all.compact_map do |item|
          facts = Walk.with_database(Walk::Engine, item) do |database|
            database.is_a?(Walk::Engine) ? database.update_facts(item.statement, item.path) : nil
          end
          "#{item.expected_facts} expected, but there is #{facts}: #{item}" unless facts == item.expected_facts
        end
        list_of_faults.first(5).should eq([] of String)
      end
    end
  end

  describe ".of_insert" do
    it "reads a fact from the statement" do
      Fixture.insert_facts("INSERT INTO t (a) SELECT x FROM f").should eq(Query::InsertFact::GivesSeveralRows)
    end

    context "just past the boundary: one row of values" do
      it "reads none" do
        Fixture.insert_facts("INSERT INTO t (a) VALUES (1)").gives_several_rows?.should be_false
      end
    end

    context "at the boundary: every combination" do
      it "reads the declared facts" do
        list_of_faults = Walk::InsertCase.all.compact_map do |item|
          facts = Walk.with_database(Walk::Engine, item) do |database|
            database.is_a?(Walk::Engine) ? database.insert_facts(item.statement) : nil
          end
          "#{item.expected_facts} expected, but there is #{facts}: #{item}" unless facts == item.expected_facts
        end
        list_of_faults.first(5).should eq([] of String)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::RowTimingFacts do
  describe ".subquery?" do
    it "finds a subquery anywhere in an expression" do
      ["(SELECT 1)", "a + (SELECT 1) > 2", "EXISTS (SELECT 1)", "a IN (SELECT 1)", "a IN t", "coalesce(a, (SELECT 1))"].each do |sql|
        Query::RowTimingFacts.subquery?(Fixture.where(sql)).should be_true
      end
    end

    context "at the boundary: the last value of a list" do
      it "finds it" do
        Query::RowTimingFacts.subquery?(Fixture.where("a IN (1, (SELECT 2))")).should be_true
      end
    end

    context "just past the boundary: a list of values" do
      it "finds none" do
        Query::RowTimingFacts.subquery?(Fixture.where("a IN (1, 2) AND b > 3")).should be_false
      end
    end
  end

  describe ".changes_other_tables?" do
    it "is true for a table with a DELETE or an UPDATE trigger" do
      Fixture.changes_other_tables?("CREATE TRIGGER r AFTER DELETE ON t BEGIN SELECT 1; END").should be_true
      Fixture.changes_other_tables?("CREATE TRIGGER r AFTER UPDATE ON t BEGIN SELECT 1; END").should be_true
    end

    context "at the boundary: a foreign key that names the table, while foreign keys are on" do
      it "is true" do
        Fixture.changes_other_tables?("CREATE TABLE c (x REFERENCES t (id))", "PRAGMA foreign_keys = ON").should be_true
      end
    end

    context "just past the boundary: foreign keys off, or an INSERT trigger alone" do
      it "is false" do
        Fixture.changes_other_tables?("CREATE TABLE c (x REFERENCES t (id))").should be_false
        Fixture.changes_other_tables?("CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END").should be_false
      end
    end
  end
end

describe "The rows a write stores, by when it reads them" do
  it "are the model's for every UPDATE" do
    list = Walk::UpdateCase.all.reject(&.decided_by_an_unread_index?)
    Walk.list_of_faults(Walk::Engine, list).first(5).should eq([] of String)
  end

  it "leave two UPDATEs of a WITHOUT ROWID table to #408" do
    list = Walk::UpdateCase.all.select(&.decided_by_an_unread_index?)
    Walk.list_of_faults(Walk::Engine, list).size.should eq(2)
    list.size.should eq(2)
  end

  it "are the model's for every INSERT" do
    Walk.list_of_faults(Walk::Engine, Walk::InsertCase.all).first(5).should eq([] of String)
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "are C's own for every UPDATE" do
      Walk.list_of_faults(Walk::Reference, Walk::UpdateCase.all).first(5).should eq([] of String)
    end

    it "are C's own for every INSERT" do
      Walk.list_of_faults(Walk::Reference, Walk::InsertCase.all).first(5).should eq([] of String)
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("are C's own for every UPDATE and INSERT")
  end
end

# The failing triggers can run only after the winning assignment and the
# earlier write have both taken effect. An INSERT trigger on p would make
# SQLite store the source first, so observe the cascade on c instead.
describe "Repeated targets while reading earlier writes (#379, #380, #405)" do
  [
    {
      "INSERT SELECT keeps the first v and skips the deleted second child",
      ["PRAGMA foreign_keys = ON", "CREATE TABLE p(id INTEGER PRIMARY KEY, v)",
       "CREATE TABLE c(x INTEGER PRIMARY KEY, parent REFERENCES p(id) ON DELETE CASCADE, v)",
       "INSERT INTO p VALUES (1, 0), (3, 0)", "INSERT INTO c VALUES (1, 1, 11), (2, 1, 22), (3, 3, 33)"],
      "INSERT OR REPLACE INTO p(id, v, v) SELECT parent, v, v + 100 FROM c",
      "BEFORE DELETE ON c WHEN old.x = 3 AND (SELECT v FROM p WHERE id = 1) = 11",
      "SELECT (SELECT v FROM p WHERE id = 1), (SELECT v FROM p WHERE id = 3), (SELECT count(*) FROM c)",
      [0_i64, 0_i64, 3_i64] of ReplaceDifferential::Value,
      [11_i64, 33_i64, 0_i64] of ReplaceDifferential::Value,
      2_u8,
      false,
    },
    {
      "UPDATE keeps the last v and reads the preceding updated value",
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, v)", "INSERT INTO t VALUES (1, 1), (2, 2), (3, 3)"],
      "UPDATE t SET v = -1, v = v + coalesce((SELECT prev.v FROM t AS prev WHERE prev.id = t.id - 1), 0)",
      "AFTER UPDATE ON t WHEN new.id = 3 AND new.v = 6",
      "SELECT (SELECT v FROM t WHERE id = 1), (SELECT v FROM t WHERE id = 2), (SELECT v FROM t WHERE id = 3)",
      [1_i64, 2_i64, 3_i64] of ReplaceDifferential::Value,
      [1_i64, 3_i64, 6_i64] of ReplaceDifferential::Value,
      3_u8,
      true,
    },
  ].each do |description, setup, write, event, read, before_rows, after_rows, changes, older_keeps_rows|
    describe description do
      [false, true].each do |bad_key|
        it bad_key ? "checks rollback on a bad trigger key" : "stores the winning values" do
          ReplaceDifferential.with_pair do |pair|
            setup.each { |sql| pair.step(sql).should be_nil }
            pair.step("CREATE TABLE k(id INTEGER PRIMARY KEY)").should be_nil
            if bad_key
              pair.step("CREATE TRIGGER fail_key #{event} BEGIN INSERT OR IGNORE INTO k(id, id) VALUES (8, 'zz'); END").should be_nil
            end
            pair.step("BEGIN").should be_nil
            pair.step("INSERT INTO k VALUES (7)").should be_nil
            pair.c_step(read).outcome.list_of_rows.should eq([before_rows])
            pair.engine_step(read).outcome.list_of_rows.should eq([before_rows])
            reference = pair.c_step(write)
            engine = pair.engine_step(write)
            reference.outcome.error.should eq(bad_key ? "datatype mismatch" : nil)
            reference.changes.should eq(bad_key ? 0_u8 : changes)
            SQLiteWriteOracle::Pair.difference(reference, engine, ordered: true).should be_nil
            pair.autocommit?.should be_false
            pair.session.in_transaction?.should be_true
            # SQLite 3.51 keeps this UPDATE after the trigger fails. The
            # cascade already requires a statement journal on every version.
            older = pair.c_step("SELECT sqlite_version() < '3.55'").outcome.list_of_rows == [[1_i64]]
            grant_rows = bad_key && !older_keeps_rows ? before_rows : after_rows
            c_rows = bad_key && !(older && older_keeps_rows) ? before_rows : after_rows
            pair.c_step(read).outcome.list_of_rows.should eq([c_rows])
            pair.engine_step(read).outcome.list_of_rows.should eq([grant_rows])
            pair.step("COMMIT").should be_nil
            pair.autocommit?.should be_true
            pair.session.in_transaction?.should be_false
            pair.c_step(read).outcome.list_of_rows.should eq([c_rows])
            pair.engine_step(read).outcome.list_of_rows.should eq([grant_rows])
            pair.engine_step("SELECT id FROM k").outcome.list_of_rows.should eq([[7_i64]])
            pair.c_step("SELECT id FROM k").outcome.list_of_rows.should eq([[7_i64]])
            pair.step("PRAGMA integrity_check").should be_nil
            pair.file_difference.should be_nil if c_rows == grant_rows
          end
        end
      end
    end
  end
end
