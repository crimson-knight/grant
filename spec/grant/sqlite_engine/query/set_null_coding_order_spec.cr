require "spec"
require "file_utils"
require "../../../../src/grant/sqlite_engine"

# The new-parent check C skips while the SET NULL action of a foreign key is
# the newest trigger program a statement has coded (fkey.c isSetNullAction),
# reached through every coding order #155 names: a BEFORE trigger, a trigger
# body, another table's trigger, a reused program, an upsert, an action's
# own DELETE. same_table_reads_differential_spec.cr runs the same shapes
# against C SQLite 3.51.0; these examples pin each method's part on Grant's
# engine alone. "Accepted" keeps a row whose parent is missing, as C does;
# "refused" is C's "FOREIGN KEY constraint failed".
module SetNullOrderFixture
  # Removed after the suite (Spec.after_suite below).
  class_getter scratch : String { File.tempname("grant_set_null_order").tap { |path| Dir.mkdir_p(path) } }

  BASE = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, n INTEGER)",
    "INSERT INTO p VALUES (1, NULL, 0), (2, 1, 0)",
    "CREATE TABLE log(x)",
  ]
  DELETES = "DELETE FROM p WHERE id = 1000"

  # A session on a new database.
  def self.session : Grant::SQLiteEngine::Query::Session
    path = File.join(scratch, "#{Random::Secure.hex(6)}.db")
    Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.open(path, read_write: true))
  end

  def self.run(session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  # The ids in p after BASE (or *base*) and *list_of_statements* run on a
  # new database.
  def self.ids_after(list_of_statements : Array(String), base : Array(String) = BASE) : Array(Int64)
    session = self.session
    (base + list_of_statements).each { |sql| run(session, sql) }
    query = session.prepare("SELECT id FROM p ORDER BY id")
    ids = [] of Int64
    while query.step
      ids << query.row[0].as(Int64)
    end
    session.database.close
    ids
  end

  BEFORE_INSERT_DELETES = "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{DELETES}; END"
  INSERT_ORPHAN         = "INSERT INTO p VALUES (5, 77, 0)"

  # A trigger body on log that deletes, then inserts an orphan (accepted),
  # or inserts first (refused).
  BODY_DELETE_THEN_INSERT = "CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN #{DELETES}; INSERT INTO p VALUES (6, 66, 0); END"
  BODY_INSERT_THEN_DELETE = "CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN INSERT INTO p VALUES (6, 66, 0); #{DELETES}; END"

  # A program coded after the action: log's AFTER INSERT trigger.
  LOG_AFTER_INSERT = "CREATE TRIGGER log_ai AFTER INSERT ON log BEGIN SELECT 1; END"

  # ON DELETE CASCADE from q into r, whose DELETE trigger codes the action.
  CASCADE = [
    "CREATE TABLE q(id INTEGER PRIMARY KEY)",
    "INSERT INTO q VALUES (1)",
    "CREATE TABLE r(id INTEGER PRIMARY KEY, q_id INTEGER REFERENCES q(id) ON DELETE CASCADE)",
    "INSERT INTO r VALUES (1, 1)",
  ]

  # p with a unique column u and an UPDATE trigger, so a SET NULL action's
  # UPDATE codes a program after it.
  UNIQUE_U = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, u INTEGER UNIQUE)",
    "INSERT INTO p VALUES (1, NULL, 1), (2, 1, 2)",
    "CREATE TRIGGER p_au AFTER UPDATE ON p BEGIN SELECT 1; END",
  ]

  # A view over log with an INSTEAD OF INSERT trigger, and t2, whose
  # trigger body the examples write.
  VIEW = [
    "CREATE VIEW v AS SELECT x FROM log",
    "CREATE TABLE t2(x)",
    "CREATE TRIGGER v_ii INSTEAD OF INSERT ON v BEGIN SELECT 1; END",
  ]

  # A WITHOUT ROWID table whose PRIMARY KEY is ON CONFLICT REPLACE (C
  # lists it after k and the newer u), with unique k and REPLACE index u:
  # the table and its k and u rules.
  def self.keyless_table : {Grant::SQLiteEngine::Query::WriteTable, Grant::SQLiteEngine::Query::IndexRule, Grant::SQLiteEngine::Query::IndexRule}
    session = self.session
    run(session, "CREATE TABLE p(id INT PRIMARY KEY ON CONFLICT REPLACE, k INTEGER UNIQUE, u INTEGER UNIQUE ON CONFLICT REPLACE) WITHOUT ROWID")
    table = session.write_table("p") || raise "no table p"
    rules = table.list_of_indexes
    k = rules.find { |rule| rule.layout.list_of_key_positions.first? == 1 } || raise "no index on k"
    u = rules.find { |rule| rule.layout.list_of_key_positions.first? == 2 } || raise "no index on u"
    {table, k, u}
  end

  # The check order of an upsert with *clauses* on *table*.
  def self.upsert_order(table : Grant::SQLiteEngine::Query::WriteTable, clauses : String) : Array(Grant::SQLiteEngine::Query::IndexRule?)
    statement = Grant::SQLiteEngine::SQL::Parser.parse("INSERT INTO p VALUES (1, 1, 1) #{clauses}")
    raise "not an INSERT" unless statement.is_a?(Grant::SQLiteEngine::SQL::Insert)
    plan = Grant::SQLiteEngine::Query::UpsertPlan.compile(table, statement.upserts, "p") || raise "no upsert"
    plan.list_of_rules_in_check_order(table)
  end

  # Table p with two unique indexes, read by a session of its own.
  def self.indexed_table : Grant::SQLiteEngine::Query::WriteTable
    session = self.session
    (BASE + ["CREATE UNIQUE INDEX p_n ON p(id, n)", "CREATE UNIQUE INDEX p_parent ON p(parent, id)"]).each { |sql| run(session, sql) }
    session.write_table("p") || raise "no table p"
  end

  # Three foreign keys on one child column, the third written as the first.
  def self.sibling_rules : Array(Grant::SQLiteEngine::Query::ForeignKeyRule)
    session = self.session
    run(session, "CREATE TABLE q(a UNIQUE, b UNIQUE)")
    run(session, "CREATE TABLE s(x REFERENCES q(a) ON DELETE SET NULL REFERENCES q(b) REFERENCES q(a) ON DELETE SET NULL)")
    (session.write_table("s") || raise "no table s").list_of_foreign_keys
  end

  # The first trigger on p and the foreign key of p, read by a session.
  def self.trigger_and_rule : {Grant::SQLiteEngine::Query::TriggerDefinition, Grant::SQLiteEngine::Query::ForeignKeyRule}
    session = self.session
    (BASE + [BEFORE_INSERT_DELETES]).each { |sql| run(session, sql) }
    table = session.write_table("p") || raise "no table p"
    {table.list_of_triggers(session).first, table.list_of_foreign_keys.first}
  end
end

Spec.after_suite { FileUtils.rm_rf(SetNullOrderFixture.scratch) }

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#unchecked_new_parent" do
    it "skips the INSERT's check after a BEFORE INSERT trigger codes the SET NULL action" do
      SetNullOrderFixture.ids_after([SetNullOrderFixture::BEFORE_INSERT_DELETES, SetNullOrderFixture::INSERT_ORPHAN]).should eq([1_i64, 2_i64, 5_i64])
    end

    context "at the boundary: the action is the last program coded before the check" do
      it "accepts the orphan" do
        SetNullOrderFixture.ids_after([
          "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN INSERT INTO log VALUES (1); #{SetNullOrderFixture::DELETES}; END",
          SetNullOrderFixture::LOG_AFTER_INSERT, SetNullOrderFixture::INSERT_ORPHAN,
        ]).should eq([1_i64, 2_i64, 5_i64])
      end
    end

    context "just past the boundary: one program coded after the action" do
      it "refuses the orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([
            "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO log VALUES (1); END",
            SetNullOrderFixture::LOG_AFTER_INSERT, SetNullOrderFixture::INSERT_ORPHAN,
          ])
        end
      end
    end
  end

  describe "#unchecked_new_parent_at" do
    it "skips the check of a trigger step coded after the body's delete" do
      SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_DELETE_THEN_INSERT, "INSERT INTO log VALUES (1)"]).should eq([1_i64, 2_i64, 6_i64])
    end

    context "at the boundary: the step right after the delete" do
      it "accepts the orphan the step inserts" do
        SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_DELETE_THEN_INSERT, "INSERT INTO log VALUES (1)"]).size.should eq(3)
      end
    end

    context "just past the boundary: the step before the delete" do
      it "refuses the orphan the step inserts" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_INSERT_THEN_DELETE, "INSERT INTO log VALUES (1)"])
        end
      end
    end
  end

  describe ".same_rule?" do
    it "finds one key in two copies of its table's rules" do
      first, second = SetNullOrderFixture.sibling_rules, SetNullOrderFixture.sibling_rules
      Grant::SQLiteEngine::Query::WriteRun.same_rule?(first[0], second[0]).should be_true
    end

    context "at the boundary: a sibling on the same columns that names another parent column" do
      it "is another key" do
        rules = SetNullOrderFixture.sibling_rules
        Grant::SQLiteEngine::Query::WriteRun.same_rule?(rules[0], rules[1]).should be_false
      end
    end

    context "just past the boundary: the same declaration written twice" do
      it "is another key" do
        rules = SetNullOrderFixture.sibling_rules
        Grant::SQLiteEngine::Query::WriteRun.same_rule?(rules[0], rules[2]).should_not be_true
      end
    end
  end

  describe "#with_check_site" do
    it "gives every firing of a reused program the site it was coded at" do
      SetNullOrderFixture.ids_after([
        "CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (new.x + 10, new.x + 70, 0); END",
        "INSERT INTO log VALUES (1), (2)",
      ]).should eq([1_i64, 2_i64, 11_i64, 12_i64])
    end

    context "at the boundary: one firing" do
      it "accepts its orphan" do
        SetNullOrderFixture.ids_after([
          "CREATE TRIGGER log_bi BEFORE INSERT ON log BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (new.x + 10, new.x + 70, 0); END",
          "INSERT INTO log VALUES (1)",
        ]).should eq([1_i64, 2_i64, 11_i64])
      end
    end

    context "just past the boundary: the statement's own rows, outside the trigger's site" do
      it "refuses the statement's orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_DELETE_THEN_INSERT, SetNullOrderFixture::INSERT_ORPHAN])
        end
      end
    end
  end

  describe ".trigger_site" do
    it "tells the steps of one program apart" do
      trigger, _ = SetNullOrderFixture.trigger_and_rule
      default = Grant::SQLiteEngine::Query::ConflictAction::Default
      Grant::SQLiteEngine::Query::WriteRun.trigger_site(trigger, default, 0_u32).should_not eq(
        Grant::SQLiteEngine::Query::WriteRun.trigger_site(trigger, default, 1_u32))
    end

    context "at the boundary: the same step of the same program" do
      it "is the same site" do
        trigger, _ = SetNullOrderFixture.trigger_and_rule
        default = Grant::SQLiteEngine::Query::ConflictAction::Default
        Grant::SQLiteEngine::Query::WriteRun.trigger_site(trigger, default, 0_u32).should eq(
          Grant::SQLiteEngine::Query::WriteRun.trigger_site(trigger, default, 0_u32))
      end
    end

    context "just past the boundary: the same step coded for another conflict policy" do
      it "is another site" do
        trigger, _ = SetNullOrderFixture.trigger_and_rule
        Grant::SQLiteEngine::Query::WriteRun.trigger_site(trigger, Grant::SQLiteEngine::Query::ConflictAction::Default, 0_u32).should_not eq(
          Grant::SQLiteEngine::Query::WriteRun.trigger_site(trigger, Grant::SQLiteEngine::Query::ConflictAction::Abort, 0_u32))
      end
    end
  end

  describe ".action_site" do
    it "names the foreign key's ON DELETE action" do
      _, rule = SetNullOrderFixture.trigger_and_rule
      Grant::SQLiteEngine::Query::WriteRun.action_site(rule, false).should eq(
        Grant::SQLiteEngine::Query::CheckSite.new(Grant::SQLiteEngine::Query::CheckSiteKind::OnDeleteAction, rule.object_id,
          Grant::SQLiteEngine::Query::ConflictAction::Abort, 0_u32, Grant::SQLiteEngine::Query::WriteRun::NO_UPSERT))
    end

    context "at the boundary: the same action twice" do
      it "is the same site" do
        _, rule = SetNullOrderFixture.trigger_and_rule
        Grant::SQLiteEngine::Query::WriteRun.action_site(rule, true).should eq(Grant::SQLiteEngine::Query::WriteRun.action_site(rule, true))
      end
    end

    context "just past the boundary: the ON UPDATE action of the same key" do
      it "is another site" do
        _, rule = SetNullOrderFixture.trigger_and_rule
        Grant::SQLiteEngine::Query::WriteRun.action_site(rule, true).should_not eq(Grant::SQLiteEngine::Query::WriteRun.action_site(rule, false))
      end
    end
  end

  describe "#code_view_write_order" do
    it "codes an INSTEAD OF trigger body, whose delete then insert C skips" do
      SetNullOrderFixture.ids_after([
        "CREATE VIEW v AS SELECT x FROM log",
        "CREATE TRIGGER v_ii INSTEAD OF INSERT ON v BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (6, 66, 0); END",
        "INSERT INTO v VALUES (1)",
      ]).should eq([1_i64, 2_i64, 6_i64])
    end

    context "at the boundary: a view write coded before the action" do
      it "accepts the body's orphan" do
        SetNullOrderFixture.ids_after(SetNullOrderFixture::VIEW + [
          "CREATE TRIGGER t2_bi BEFORE INSERT ON t2 BEGIN INSERT INTO v VALUES (1); #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (6, 66, 0); END",
          "INSERT INTO t2 VALUES (1)",
        ]).should eq([1_i64, 2_i64, 6_i64])
      end
    end

    context "just past the boundary: a view write coded after the action" do
      it "refuses the body's orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(SetNullOrderFixture::VIEW + [
            "CREATE TRIGGER t2_bi BEFORE INSERT ON t2 BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO v VALUES (1); INSERT INTO p VALUES (6, 66, 0); END",
            "INSERT INTO t2 VALUES (1)",
          ])
        end
      end
    end
  end

  describe ".upsert_constraint" do
    it "names the rowid 1" do
      table = SetNullOrderFixture.indexed_table
      Grant::SQLiteEngine::Query::WriteRun.upsert_constraint(table, nil).should eq(1_u16)
    end

    context "at the boundary: the first and the last index" do
      it "names them 2 and one past their count" do
        table = SetNullOrderFixture.indexed_table
        list = table.list_of_indexes
        Grant::SQLiteEngine::Query::WriteRun.upsert_constraint(table, list.first).should eq(2_u16)
        Grant::SQLiteEngine::Query::WriteRun.upsert_constraint(table, list.last).should eq((list.size + 1).to_u16)
      end
    end

    context "just past the boundary: an index of another table" do
      it "raises" do
        table = SetNullOrderFixture.indexed_table
        other = SetNullOrderFixture.indexed_table
        expect_raises(Grant::SQLiteEngine::Error, "index rule not of table p") do
          Grant::SQLiteEngine::Query::WriteRun.upsert_constraint(table, other.list_of_indexes.first)
        end
      end
    end
  end

  describe "#code_insert_order" do
    it "codes BEFORE INSERT triggers before the check" do
      SetNullOrderFixture.ids_after([SetNullOrderFixture::BEFORE_INSERT_DELETES, SetNullOrderFixture::INSERT_ORPHAN]).should eq([1_i64, 2_i64, 5_i64])
    end

    context "at the boundary: an upsert's DO UPDATE, coded with the constraint checks" do
      it "accepts the orphan parent its UPDATE sets" do
        SetNullOrderFixture.ids_after([
          SetNullOrderFixture::BEFORE_INSERT_DELETES,
          "INSERT INTO p VALUES (2, 1, 0) ON CONFLICT(id) DO UPDATE SET parent = 88",
        ]).should eq([1_i64, 2_i64])
      end
    end

    context "just past the boundary: an AFTER INSERT trigger, coded after the check" do
      it "refuses the orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(["CREATE TRIGGER p_ai AFTER INSERT ON p BEGIN #{SetNullOrderFixture::DELETES}; END", SetNullOrderFixture::INSERT_ORPHAN])
        end
      end
    end
  end

  describe "#code_update_order" do
    it "codes BEFORE UPDATE OF triggers before the check" do
      SetNullOrderFixture.ids_after([
        "CREATE TRIGGER p_bu BEFORE UPDATE OF n ON p BEGIN #{SetNullOrderFixture::DELETES}; END",
        "UPDATE p SET n = 9, parent = 77 WHERE id = 2",
      ]).should eq([1_i64, 2_i64])
    end

    context "at the boundary: an AFTER UPDATE OF trigger, coded first for the column mask" do
      it "accepts the orphan parent" do
        SetNullOrderFixture.ids_after([
          "CREATE TRIGGER p_au AFTER UPDATE OF n ON p BEGIN #{SetNullOrderFixture::DELETES}; END",
          "UPDATE p SET n = 3, parent = 77 WHERE id = 2",
        ]).should eq([1_i64, 2_i64])
      end
    end

    context "just past the boundary: a trigger the action's own UPDATE codes again" do
      it "refuses the orphan parent" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([
            "CREATE TRIGGER p_bu BEFORE UPDATE ON p BEGIN #{SetNullOrderFixture::DELETES}; END",
            "UPDATE p SET parent = 77 WHERE id = 2",
          ])
        end
      end
    end
  end

  describe "#code_delete_order" do
    it "codes the CASCADE delete's triggers, whose body codes the action" do
      SetNullOrderFixture.ids_after(SetNullOrderFixture::CASCADE + [
        "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (7, 99, 0); END",
        "DELETE FROM q WHERE id = 1",
      ]).should eq([1_i64, 2_i64, 7_i64])
    end

    context "at the boundary: the body's insert right after its delete" do
      it "accepts the orphan" do
        SetNullOrderFixture.ids_after(SetNullOrderFixture::CASCADE + [
          "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (7, 99, 0); END",
          "DELETE FROM q WHERE id = 1",
        ]).includes?(7_i64).should be_true
      end
    end

    context "just past the boundary: the body's insert before its delete" do
      it "refuses the orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(SetNullOrderFixture::CASCADE + [
            "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN INSERT INTO p VALUES (7, 99, 0); #{SetNullOrderFixture::DELETES}; END",
            "DELETE FROM q WHERE id = 1",
          ])
        end
      end
    end
  end

  describe "#check_constraints" do
    it "runs the upsert's DO UPDATE at the upsert's own site" do
      SetNullOrderFixture.ids_after([
        SetNullOrderFixture::BEFORE_INSERT_DELETES,
        "INSERT INTO p VALUES (2, 1, 0) ON CONFLICT(id) DO UPDATE SET parent = 88",
      ]).should eq([1_i64, 2_i64])
    end

    context "at the boundary: DO UPDATE to an existing parent" do
      it "keeps the row" do
        SetNullOrderFixture.ids_after(["INSERT INTO p VALUES (2, 1, 0) ON CONFLICT(id) DO UPDATE SET parent = 1"]).should eq([1_i64, 2_i64])
      end
    end

    context "just past the boundary: DO UPDATE to a missing parent with no action coded" do
      it "refuses it" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(["INSERT INTO p VALUES (2, 1, 0) ON CONFLICT(id) DO UPDATE SET parent = 88"])
        end
      end
    end
  end

  describe "#update_row" do
    it "skips the check of an UPDATE whose AFTER trigger coded the action for the column mask" do
      SetNullOrderFixture.ids_after([
        "CREATE TRIGGER p_au AFTER UPDATE OF n ON p BEGIN #{SetNullOrderFixture::DELETES}; END",
        "UPDATE p SET n = 3, parent = 77 WHERE id = 2",
      ]).should eq([1_i64, 2_i64])
    end

    context "at the boundary: an UPDATE to an existing parent" do
      it "keeps the row" do
        SetNullOrderFixture.ids_after(["UPDATE p SET parent = 1 WHERE id = 2"]).should eq([1_i64, 2_i64])
      end
    end

    context "just past the boundary: an UPDATE to a missing parent with no action coded" do
      it "refuses it" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(["UPDATE p SET parent = 77 WHERE id = 2"])
        end
      end
    end
  end

  describe "#delete_row" do
    it "sets the children's key to NULL with the SET NULL action" do
      SetNullOrderFixture.ids_after(["DELETE FROM p WHERE id = 1", "DELETE FROM p WHERE parent IS NULL AND id = 2"]).should eq([] of Int64)
    end

    context "at the boundary: deleting a parent with one child" do
      it "keeps the child" do
        SetNullOrderFixture.ids_after(["DELETE FROM p WHERE id = 1"]).should eq([2_i64])
      end
    end

    context "just past the boundary: a CASCADE delete whose trigger inserts an orphan before coding the action" do
      it "refuses the orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(SetNullOrderFixture::CASCADE + [
            "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN INSERT INTO p VALUES (7, 99, 0); #{SetNullOrderFixture::DELETES}; END",
            "DELETE FROM q WHERE id = 1",
          ])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementPlan do
  describe "#code_set_null_order" do
    it "codes nothing for a SELECT step, so the action stays the newest program" do
      SetNullOrderFixture.ids_after([
        "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{SetNullOrderFixture::DELETES}; SELECT 1; END",
        SetNullOrderFixture::INSERT_ORPHAN,
      ]).should eq([1_i64, 2_i64, 5_i64])
    end

    context "at the boundary: an INSERT step into a table with no trigger" do
      it "codes nothing either" do
        SetNullOrderFixture.ids_after([
          "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO log VALUES (1); END",
          SetNullOrderFixture::INSERT_ORPHAN,
        ]).should eq([1_i64, 2_i64, 5_i64])
      end
    end

    context "just past the boundary: an INSERT step into a table with a trigger" do
      it "codes that trigger, and the orphan is refused" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([
            "CREATE TRIGGER p_bi BEFORE INSERT ON p BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO log VALUES (1); END",
            SetNullOrderFixture::LOG_AFTER_INSERT, SetNullOrderFixture::INSERT_ORPHAN,
          ])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::TriggerProgram do
  describe "#compile" do
    it "keeps the conflict policy it was compiled for" do
      session = SetNullOrderFixture.session
      (SetNullOrderFixture::BASE + [SetNullOrderFixture::BEFORE_INSERT_DELETES]).each { |sql| SetNullOrderFixture.run(session, sql) }
      table = session.write_table("p") || raise "no table p"
      program = Grant::SQLiteEngine::Query::TriggerProgram.new(table.list_of_triggers(session).first, table.trigger_target)
      program.compile(session, Grant::SQLiteEngine::Query::ConflictAction::Replace)
      program.override.should eq(Grant::SQLiteEngine::Query::ConflictAction::Replace)
      program.list_of_steps.size.should eq(1)
    end

    context "at the boundary: a program compiled for the default policy" do
      it "keeps Default, so each step uses its own" do
        SetNullOrderFixture.ids_after([SetNullOrderFixture::BEFORE_INSERT_DELETES, SetNullOrderFixture::INSERT_ORPHAN]).size.should eq(3)
      end
    end

    context "just past the boundary: the same trigger compiled for another policy is another program" do
      it "lets the action's UPDATE code it again, and the orphan is refused" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([
            "CREATE TRIGGER p_bu BEFORE UPDATE ON p BEGIN #{SetNullOrderFixture::DELETES}; END",
            "UPDATE p SET parent = 77 WHERE id = 2",
          ])
        end
      end
    end
  end

  describe "#fire" do
    it "runs each step at its own check site" do
      SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_DELETE_THEN_INSERT, "INSERT INTO log VALUES (1)"]).should eq([1_i64, 2_i64, 6_i64])
    end

    context "at the boundary: the second step" do
      it "is skipped after the first step's delete" do
        SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_DELETE_THEN_INSERT, "INSERT INTO log VALUES (1)"]).last.should eq(6_i64)
      end
    end

    context "just past the boundary: the first step" do
      it "is checked, and the orphan is refused" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([SetNullOrderFixture::BODY_INSERT_THEN_DELETE, "INSERT INTO log VALUES (1)"])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe "#run" do
    it "skips the statement's own check when its trigger codes the action" do
      SetNullOrderFixture.ids_after([SetNullOrderFixture::BEFORE_INSERT_DELETES, SetNullOrderFixture::INSERT_ORPHAN]).should eq([1_i64, 2_i64, 5_i64])
    end

    context "at the boundary: a WHEN that is false still codes the program" do
      it "accepts the orphan" do
        SetNullOrderFixture.ids_after([
          "CREATE TRIGGER p_bi BEFORE INSERT ON p WHEN 0 BEGIN #{SetNullOrderFixture::DELETES}; END",
          SetNullOrderFixture::INSERT_ORPHAN,
        ]).should eq([1_i64, 2_i64, 5_i64])
      end
    end

    context "just past the boundary: no trigger codes the action" do
      it "refuses the orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after([SetNullOrderFixture::INSERT_ORPHAN])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdatePlan do
  describe "#run" do
    it "skips the UPDATE's check when its column mask codes a trigger that codes the action" do
      SetNullOrderFixture.ids_after([
        "CREATE TRIGGER p_au AFTER UPDATE OF n ON p BEGIN #{SetNullOrderFixture::DELETES}; END",
        "UPDATE p SET n = 3, parent = 77 WHERE id = 2",
      ]).should eq([1_i64, 2_i64])
    end

    context "at the boundary: an UPDATE OR REPLACE whose REPLACE delete codes the action last" do
      it "accepts the orphan parent" do
        SetNullOrderFixture.ids_after([
          "INSERT INTO p VALUES (3, NULL, 0), (4, 2, 0)",
          "UPDATE OR REPLACE p SET id = CASE id WHEN 4 THEN 3 ELSE id END, parent = 77 WHERE id IN (2, 4)",
        ]).should eq([1_i64, 2_i64, 3_i64])
      end
    end

    context "just past the boundary: an UPDATE OR REPLACE that codes no REPLACE" do
      it "refuses the orphan parent" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(["UPDATE OR REPLACE p SET parent = 9 WHERE id = 2"])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::DeletePlan do
  describe "#run" do
    it "codes the action its rows' parents need, and the trigger body after it skips the check" do
      SetNullOrderFixture.ids_after(SetNullOrderFixture::CASCADE + [
        "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN #{SetNullOrderFixture::DELETES}; INSERT INTO p VALUES (7, 99, 0); END",
        "DELETE FROM q WHERE id = 1",
      ]).should eq([1_i64, 2_i64, 7_i64])
    end

    context "at the boundary: a DELETE of a parent with a child" do
      it "sets the child's key to NULL and keeps it" do
        SetNullOrderFixture.ids_after(["DELETE FROM p WHERE id = 1"]).should eq([2_i64])
      end
    end

    context "just past the boundary: the trigger body inserts before it deletes" do
      it "refuses the orphan" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(SetNullOrderFixture::CASCADE + [
            "CREATE TRIGGER r_bd BEFORE DELETE ON r BEGIN INSERT INTO p VALUES (7, 99, 0); #{SetNullOrderFixture::DELETES}; END",
            "DELETE FROM q WHERE id = 1",
          ])
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe "#code_set_null_order" do
    it "codes an upsert on one index before a REPLACE index's delete, as C does" do
      base = SetNullOrderFixture::UNIQUE_U.dup
      base[1] = "CREATE TABLE p(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES p(id) ON DELETE SET NULL, k INTEGER UNIQUE, u INTEGER UNIQUE ON CONFLICT REPLACE)"
      base[2] = "INSERT INTO p VALUES (1, NULL, 1, 1), (2, 1, 2, 2)"
      SetNullOrderFixture.ids_after(["INSERT INTO p VALUES (5, 77, 5, 2) ON CONFLICT(k) DO UPDATE SET k = excluded.k"], base).should eq([1_i64, 5_i64])
    end

    context "at the boundary: the rowid's upsert, coded before the index's REPLACE delete" do
      it "accepts the orphan parent" do
        SetNullOrderFixture.ids_after(["INSERT OR REPLACE INTO p VALUES (5, 77, 2) ON CONFLICT(id) DO UPDATE SET u = excluded.u"],
          SetNullOrderFixture::UNIQUE_U).should eq([1_i64, 5_i64])
      end
    end

    context "just past the boundary: the rowid's REPLACE delete, coded before the index's upsert" do
      it "refuses the orphan parent" do
        expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") do
          SetNullOrderFixture.ids_after(["INSERT OR REPLACE INTO p VALUES (2, 77, 9) ON CONFLICT(u) DO UPDATE SET parent = excluded.parent"],
            SetNullOrderFixture::UNIQUE_U)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpsertPlan do
  describe "#list_of_rules_in_check_order" do
    it "puts each targeted key first, in clause order, then the rest" do
      table, k, u = SetNullOrderFixture.keyless_table
      SetNullOrderFixture.upsert_order(table, "ON CONFLICT(u) DO NOTHING ON CONFLICT(k) DO NOTHING").should eq([u, k, nil])
    end

    context "at the boundary: the first clause targets the WITHOUT ROWID primary key" do
      it "checks the primary key first" do
        table, k, u = SetNullOrderFixture.keyless_table
        SetNullOrderFixture.upsert_order(table, "ON CONFLICT(id) DO NOTHING ON CONFLICT(k) DO NOTHING").should eq([nil, k, u])
      end
    end

    context "just past the boundary: the second clause targets the primary key" do
      it "checks it second, not in the table's order" do
        table, k, u = SetNullOrderFixture.keyless_table
        order = SetNullOrderFixture.upsert_order(table, "ON CONFLICT(k) DO NOTHING ON CONFLICT(id) DO NOTHING")
        order.should eq([k, nil, u])
        order.should_not eq(table.list_of_rules_in_check_order)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::CheckSite do
  describe "#for_upsert" do
    it "keeps the site and names the constraint" do
      site = Grant::SQLiteEngine::Query::WriteRun::TOP_SITE.for_upsert(2_u16)
      site.kind.should eq(Grant::SQLiteEngine::Query::CheckSiteKind::Statement)
      site.upsert_constraint.should eq(2_u16)
    end

    context "at the boundary: the largest constraint number" do
      it "keeps it" do
        Grant::SQLiteEngine::Query::WriteRun::TOP_SITE.for_upsert(UInt16::MAX).upsert_constraint.should eq(UInt16::MAX)
      end
    end

    context "just past the boundary: no upsert" do
      it "is the site itself, and another site than any upsert's" do
        top = Grant::SQLiteEngine::Query::WriteRun::TOP_SITE
        top.for_upsert(Grant::SQLiteEngine::Query::WriteRun::NO_UPSERT).should eq(top)
        top.for_upsert(1_u16).should_not eq(top)
      end
    end
  end
end
