require "spec"
require "../../../../src/grant/sqlite_engine"

# DROP TABLE turns off the triggers of the rows it deletes itself. The rows a
# foreign key action deletes or updates for it fire theirs (item 3 of #355).
# `foreign_key_drop_differential_spec.cr` compares whole statements with C SQLite.
private module DropTableTriggerFixture
  alias Engine = Grant::SQLiteEngine

  NO_VALUES = [] of Grant::SQLiteEngine::Value

  # A session with a parent p, whose DELETE trigger writes to log, and a child c,
  # whose DELETE trigger refuses the delete.
  def self.session : Engine::Query::Session
    pager = Engine::Pager.open_read_write(Engine::MemoryFileSystem.new, ":memory:")
    session = Engine::Query::Session.new(Engine::Database.new(pager))
    ["PRAGMA foreign_keys = ON", "CREATE TABLE log(x)", "CREATE TABLE p(id INTEGER PRIMARY KEY)", "CREATE TABLE c(x REFERENCES p(id) ON DELETE CASCADE)",
     "CREATE TRIGGER pd AFTER DELETE ON p BEGIN INSERT INTO log VALUES (old.id); END",
     "CREATE TRIGGER cd AFTER DELETE ON c BEGIN SELECT RAISE(ABORT, 'the child refuses'); END",
     "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (2)"].each { |sql| rows(session, sql) }
    session
  end

  def self.rows(session : Engine::Query::Session, sql : String) : Array(String)
    query = session.prepare(sql)
    rows = [] of String
    while query.step
      rows << query.row.join('|')
    end
    rows
  end

  def self.table(session : Engine::Query::Session, name : String) : Engine::Query::WriteTable
    session.write_table(name) || raise "no table #{name}"
  end

  # Runs the block on p as DROP TABLE does, with p's own triggers off.
  def self.dropping(session : Engine::Query::Session, & : Engine::Query::WriteRun, Engine::Query::WriteTable ->) : Nil
    parent = table(session, "p")
    session.run_write(NO_VALUES) do |run|
      run.triggers_disabled = true
      begin
        yield run, parent
      ensure
        run.triggers_disabled = false
      end
    end
  end

  # Deletes the row *id* of p, as DROP TABLE does.
  def self.drop_row(session : Engine::Query::Session, id : Int64) : Nil
    dropping(session) { |run, parent| run.delete_row(parent, id, [id] of Grant::SQLiteEngine::Value) }
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  fixture = DropTableTriggerFixture
  delete = Grant::SQLiteEngine::SQL::TriggerEvent::Delete

  describe "#triggers_for?" do
    it "finds the triggers of a table" do
      session = fixture.session
      parent = fixture.table(session, "p")
      session.run_write(DropTableTriggerFixture::NO_VALUES) do |run|
        run.triggers_for?(parent, delete).should be_true
        run.triggers_for?(parent, Grant::SQLiteEngine::SQL::TriggerEvent::Update).should be_false
      end
    end

    context "at the boundary: a row DROP TABLE deletes itself" do
      it "finds none" do
        fixture.dropping(fixture.session) { |run, parent| run.triggers_for?(parent, delete).should be_false }
      end
    end

    context "just past the boundary: a row a foreign key action deletes for it" do
      it "finds them, and one can refuse the DROP" do
        session = fixture.session
        expect_raises(Grant::SQLiteEngine::Error, "the child refuses") { fixture.rows(session, "DROP TABLE p") }
        fixture.rows(session, "SELECT id FROM p ORDER BY id").should eq(["1", "2"])
      end
    end
  end

  describe "#triggers_fire?" do
    it "finds the triggers of a table for their time" do
      session = fixture.session
      parent = fixture.table(session, "p")
      session.run_write(DropTableTriggerFixture::NO_VALUES) do |run|
        run.triggers_fire?(parent, delete, before: false).should be_true
        run.triggers_fire?(parent, delete, before: true).should be_false
      end
    end

    context "at the boundary: a row DROP TABLE deletes itself" do
      it "finds none" do
        fixture.dropping(fixture.session) { |run, parent| run.triggers_fire?(parent, delete, before: false).should be_false }
      end
    end

    context "just past the boundary: a row a foreign key action deletes for it" do
      it "finds them, and one can refuse the delete" do
        session = fixture.session
        expect_raises(Grant::SQLiteEngine::Error, "the child refuses") { fixture.drop_row(session, 2_i64) }
      end
    end
  end

  describe "#enter_trigger" do
    it "saves the action depth and restores the outer count on return" do
      session = fixture.session
      trigger = fixture.table(session, "c").list_of_triggers(session).first
      fixture.dropping(session) do |run, parent|
        run.nested = 1
        state = run.enter_trigger(trigger)
        state.nested.should eq(1_u32)
        state.step_changes.should eq(0_u64)
        state.changes.should eq(session.changes)
        run.nested.should eq(0_u32)
        run.triggers_for?(parent, delete).should be_true
        run.leave_trigger(state)
        run.nested.should eq(1_u32)
        run.nested = 0
        run.triggers_for?(parent, delete).should be_false
      end
    end

    context "at the boundary: the last trigger frame" do
      it "accepts 1,000 frames and restores the DROP after the last return" do
        session = fixture.session
        trigger = fixture.table(session, "c").list_of_triggers(session).first
        fixture.dropping(session) do |run, parent|
          frames = Array.new(1000_u16) { run.enter_trigger(trigger) }
          run.trigger_depth.should eq(1000_u16)
          run.triggers_for?(parent, delete).should be_true
          frames.reverse_each { |frame| run.leave_trigger(frame) }
          run.trigger_depth.should eq(0_u16)
          run.triggers_for?(parent, delete).should be_false
        end
      end
    end

    context "just past the boundary: one more trigger" do
      it "refuses frame 1,001 without changing the stack" do
        session = fixture.session
        trigger = fixture.table(session, "c").list_of_triggers(session).first
        fixture.dropping(session) do |run, parent|
          frames = Array.new(1000_u16) { run.enter_trigger(trigger) }
          expect_raises(Grant::SQLiteEngine::SQLError, "too many levels of trigger recursion") { run.enter_trigger(trigger) }
          run.trigger_depth.should eq(1000_u16)
          frames.reverse_each { |frame| run.leave_trigger(frame) }
          run.trigger_depth.should eq(0_u16)
          run.triggers_for?(parent, delete).should be_false
        end
      end
    end
  end

  describe "#leave_trigger" do
    it "restores the silent DROP after both child triggers see only completed writes" do
      session = fixture.session
      fixture.rows(session, "DROP TRIGGER cd")
      fixture.rows(session, "INSERT INTO c VALUES (2)")
      fixture.rows(session, "CREATE TRIGGER cd AFTER DELETE ON c BEGIN INSERT INTO log VALUES (total_changes()); END")
      before = session.total_changes.to_u64
      fixture.dropping(session) do |run, parent|
        run.triggers_for?(parent, delete).should be_false
        run.delete_row(parent, 2_i64, [2_i64] of Grant::SQLiteEngine::Value)
        run.trigger_depth.should eq(0_u16)
        run.triggers_for?(parent, delete).should be_false
        session.total_changes.should eq(before + 4_u64)
        run.delete_row(parent, 1_i64, [1_i64] of Grant::SQLiteEngine::Value)
      end
      fixture.rows(session, "SELECT x FROM log ORDER BY rowid").should eq([before.to_s, (before + 1_u64).to_s])
      session.total_changes.should eq(before + 6_u64)
    end

    context "at the boundary: no child matches" do
      it "counts only the parent" do
        session = fixture.session
        before = session.total_changes.to_u64
        fixture.drop_row(session, 1_i64)
        session.total_changes.should eq(before + 1_u64)
        fixture.rows(session, "SELECT x FROM log").should be_empty
      end
    end

    context "just past the boundary: the second child refuses the action" do
      it "keeps completed steps and discards the action count" do
        session = fixture.session
        fixture.rows(session, "DROP TRIGGER cd")
        fixture.rows(session, "INSERT INTO c VALUES (2)")
        fixture.rows(session, "CREATE TRIGGER cd AFTER DELETE ON c BEGIN INSERT INTO log VALUES (old.x); SELECT RAISE(ABORT, 'second child') WHERE old.rowid = 2; END")
        before = session.total_changes.to_u64
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "second child") { fixture.drop_row(session, 2_i64) }
        session.changes.should eq(0_u8)
        session.total_changes.should eq(before + 2_u64)
        fixture.rows(session, "SELECT x FROM c").should eq(["2", "2"])
        fixture.rows(session, "SELECT x FROM log").should be_empty
      end
    end
  end

  describe "#fire_table_triggers" do
    it "fires the triggers of a deleted row" do
      session = fixture.session
      fixture.rows(session, "DELETE FROM p WHERE id = 1")
      fixture.rows(session, "SELECT x FROM log").should eq(["1"])
    end

    context "at the boundary: a row DROP TABLE deletes itself" do
      it "fires none" do
        session = fixture.session
        fixture.drop_row(session, 1_i64)
        fixture.rows(session, "SELECT id FROM p").should eq(["2"])
        fixture.rows(session, "SELECT x FROM log").should be_empty
      end
    end

    context "just past the boundary: a row a foreign key action deletes for it" do
      it "fires them, and a refusal keeps both rows" do
        session = fixture.session
        expect_raises(Grant::SQLiteEngine::Error, "the child refuses") { fixture.drop_row(session, 2_i64) }
        fixture.rows(session, "SELECT x FROM c").should eq(["2"])
        fixture.rows(session, "SELECT x FROM log").should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::TriggerProgramCache do
  fixture = DropTableTriggerFixture
  cache = Grant::SQLiteEngine::Query::TriggerProgramCache

  describe ".for_drop" do
    it "remembers why a trigger did not compile" do
      session = fixture.session
      fixture.rows(session, "CREATE TRIGGER broken AFTER DELETE ON log BEGIN INSERT INTO gone VALUES (1); END")
      table = fixture.table(session, "log")
      trigger = table.list_of_triggers(session).first
      programs = cache.for_drop
      programs.compiles?(session, trigger, table.trigger_target, :default).should be_false
      fixture.rows(session, "CREATE TABLE gone(x)")
      programs.compiles?(session, trigger, table.trigger_target, :default).should be_false
      cache.for_drop.compiles?(session, trigger, table.trigger_target, :default).should be_true
    end

    context "at the boundary: a DROP that has coded no action yet" do
      it "has an empty list of them" do
        cache.for_drop.list_of_coded_actions.should eq(Set({Grant::SQLiteEngine::Query::ForeignKeyRule, Bool}).new)
      end
    end

    context "just past the boundary: the next DROP" do
      it "starts with a list of its own" do
        session = fixture.session
        programs = cache.for_drop
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :drop_table, programs).delete(fixture.table(session, "p"))
        cache.for_drop.list_of_coded_actions.try(&.size).should_not eq(programs.list_of_coded_actions.try(&.size))
      end
    end
  end

  describe "#list_of_coded_actions" do
    it "holds each action once that a DROP TABLE prepared" do
      session = fixture.session
      programs = cache.for_drop
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :drop_table, programs)
      2.times { preparation.delete(fixture.table(session, "p")) }
      programs.list_of_coded_actions.try(&.size).should eq(1_u8)
    end

    context "at the boundary: a table no key refers to" do
      it "stays empty" do
        session = fixture.session
        programs = cache.for_drop
        Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :drop_table, programs).delete(fixture.table(session, "log"))
        programs.list_of_coded_actions.try(&.size).should eq(0_u8)
      end
    end

    context "just past the boundary: the programs of any other statement" do
      it "is nil, so an action's triggers compile as they fire" do
        cache.new.list_of_coded_actions.should be_nil
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::SchemaPlan do
  fixture = DropTableTriggerFixture

  # The step of c's trigger replaces a row of q, which fires q's DELETE trigger
  # only with recursive_triggers on.
  tables = ["CREATE TABLE q(a INTEGER PRIMARY KEY)", "CREATE TRIGGER qd AFTER DELETE ON q BEGIN INSERT INTO gone VALUES (1); END",
            "DROP TRIGGER cd", "CREATE TRIGGER cd AFTER DELETE ON c BEGIN REPLACE INTO q VALUES (1); END"]

  describe "#prepare_foreign_keys" do
    it "matches fresh preparation across every ordered change of the three settings" do
      session = fixture.session
      tables.each { |sql| fixture.rows(session, sql) }
      sql = "DROP TABLE p"
      statement = Grant::SQLiteEngine::SQL::Parser.parse(sql)
      raise "expected DROP" unless statement.is_a?(Grant::SQLiteEngine::SQL::Drop)
      plan = Grant::SQLiteEngine::Query::SchemaPlan.new(session, statement, sql)
      settings = ["foreign_keys", "recursive_triggers", "defer_foreign_keys"]
      # Indexable#each_permutation counts down to -1 using the argument's type.
      orders = [0_u8, 1_u8, 2_u8, 3_u8].flat_map { |size| settings.permutations(size.to_i32) }
      orders.size.should eq(16_u8)
      orders.first.should be_empty
      orders.each do |before|
        orders.each do |after|
          [before, after, before].each do |enabled|
            (settings - enabled).each { |key| fixture.rows(session, "PRAGMA #{key} = OFF") }
            enabled.each { |key| fixture.rows(session, "PRAGMA #{key} = ON") }
            if enabled.includes?("foreign_keys") && enabled.includes?("recursive_triggers")
              expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") { session.prepare(sql) }
              expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") { plan.prepare_foreign_keys(session) }
            else
              session.prepare(sql).should_not be_nil
              plan.prepare_foreign_keys(session).should be_nil
            end
          end
        end
      end
      fixture.rows(session, "SELECT x FROM c").should eq(["2"])
    end

    it "compiles the triggers below a DROP TABLE for the settings of the moment" do
      session = fixture.session
      tables.each { |sql| fixture.rows(session, sql) }
      session.prepare("DROP TABLE p").step.should be_false
      fixture.rows(session, "SELECT x FROM c").should be_empty
    end

    context "at the boundary: recursive_triggers goes on before the DROP is prepared" do
      it "refuses the DROP while it is prepared" do
        session = fixture.session
        (tables + ["PRAGMA recursive_triggers = ON"]).each { |sql| fixture.rows(session, sql) }
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") { session.prepare("DROP TABLE p") }
      end
    end

    context "just past the boundary: recursive_triggers goes on after the DROP was prepared" do
      it "prepares it again and refuses it before a row goes" do
        session = fixture.session
        tables.each { |sql| fixture.rows(session, sql) }
        query = session.prepare("DROP TABLE p")
        fixture.rows(session, "PRAGMA recursive_triggers = ON")
        before = {session.changes, session.total_changes}
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: main.gone") { query.step }
        {session.changes, session.total_changes}.should eq(before)
        fixture.rows(session, "SELECT x FROM c").should eq(["2"])
      end
    end
  end
end
