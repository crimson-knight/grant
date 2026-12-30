require "spec"
require "../../../../src/grant/sqlite_engine"

# The write plans run their foreign key preparation when they are built
# (#255): a plan for a statement whose program C would refuse while
# preparing it is never built. foreign_key_preparation_differential_spec.cr
# compares the same statements with C SQLite 3.51.0.
module PlanForeignKeyPreparationFixture
  # c's key names p.b, which has no UNIQUE index; k's names p's rowid.
  SCHEMA = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(a INTEGER PRIMARY KEY, b, d UNIQUE)",
    "CREATE TABLE c(x REFERENCES p(b))",
    "CREATE TABLE k(y REFERENCES p)",
  ]

  MISMATCH = %(foreign key mismatch - "c" referencing "p")

  def self.session : Grant::SQLiteEngine::Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    SCHEMA.each do |sql|
      query = session.prepare(sql)
      while query.step
      end
    end
    session
  end

  def self.insert(session : Grant::SQLiteEngine::Query::Session, sql : String) : Grant::SQLiteEngine::Query::InsertPlan
    Grant::SQLiteEngine::Query::InsertPlan.new(session, Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Insert))
  end

  def self.update(session : Grant::SQLiteEngine::Query::Session, sql : String) : Grant::SQLiteEngine::Query::UpdatePlan
    Grant::SQLiteEngine::Query::UpdatePlan.new(session, Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Update))
  end

  def self.delete(session : Grant::SQLiteEngine::Query::Session, sql : String) : Grant::SQLiteEngine::Query::DeletePlan
    Grant::SQLiteEngine::Query::DeletePlan.new(session, Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Delete))
  end
end

describe Grant::SQLiteEngine::Query::ForeignKeyCheck do
  describe ".new" do
    it "locates a valid parent while preparing a named check" do
      session = PlanForeignKeyPreparationFixture.session
      Grant::SQLiteEngine::Query::ForeignKeyCheck.new(session, "k", "main").should_not be_nil
    end

    context "at the boundary: a missing parent" do
      it "prepares a scan for orphan rows" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TEMP TABLE k(y REFERENCES p)").step
        Grant::SQLiteEngine::Query::ForeignKeyCheck.new(session, "k", "temp").should_not be_nil
      end
    end

    context "just past the boundary: a view parent" do
      it "raises the mismatch before reading rows" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE VIEW vp AS SELECT a FROM p").step
        session.prepare("CREATE TABLE t(x REFERENCES vp(a))").step
        expect_raises(Grant::SQLiteEngine::SQLError, %(foreign key mismatch - "t" referencing "vp")) do
          Grant::SQLiteEngine::Query::ForeignKeyCheck.new(session, "t")
        end
      end
    end
  end

  describe "#rows" do
    it "reports the orphan from the selected schema" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("PRAGMA foreign_keys = OFF").step
      session.prepare("CREATE TEMP TABLE k(y REFERENCES p)").step
      session.prepare("INSERT INTO temp.k VALUES (1)").step
      Grant::SQLiteEngine::Query::ForeignKeyCheck.new(session, nil, "temp").rows.should eq([["k", 1_i64, "p", 0_i64] of Grant::SQLiteEngine::Value])
    end

    context "at the boundary: the first non-NULL key" do
      it "reads rows added since preparation" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        check = Grant::SQLiteEngine::Query::ForeignKeyCheck.new(session, "k")
        session.prepare("INSERT INTO k VALUES (1)").step
        check.rows.should eq([["k", 1_i64, "p", 0_i64] of Grant::SQLiteEngine::Value])
      end
    end

    context "just past the boundary: a NULL key" do
      it "omits the row even with a missing parent" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        session.prepare("CREATE TEMP TABLE k(y REFERENCES missing)").step
        session.prepare("INSERT INTO temp.k VALUES (NULL)").step
        Grant::SQLiteEngine::Query::ForeignKeyCheck.new(session, "k", "temp").rows.should be_empty
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::SchemaPlan do
  describe ".new" do
    it "prepares the implicit delete for an ordinary child" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TABLE pp(a PRIMARY KEY)").step
      session.prepare("CREATE TABLE cc(x REFERENCES pp ON DELETE SET NULL)").step
      session.prepare("DROP TABLE pp").should_not be_nil
    end

    context "at the boundary: DELETE CASCADE on a generated key" do
      it "prepares a child deletion" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TABLE pp(a PRIMARY KEY)").step
        session.prepare("CREATE TABLE cc(x, g AS (x) REFERENCES pp ON DELETE CASCADE)").step
        session.prepare("DROP TABLE pp").should_not be_nil
      end
    end

    it "prepares DROP despite a repeated parent column and enforces the valid sibling at step" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TABLE pp(a PRIMARY KEY, b, UNIQUE(a, b))").step
      session.prepare("INSERT INTO pp VALUES (1, 2)").step
      session.prepare("CREATE TABLE cc(x, g AS (x), FOREIGN KEY(g, x) REFERENCES pp(b, b) ON DELETE SET NULL)").step
      session.prepare("CREATE TABLE dd(x REFERENCES pp(a))").step
      session.prepare("INSERT INTO dd VALUES (1)").step

      expect_raises(Grant::SQLiteEngine::SQLError, %(foreign key mismatch - "cc" referencing "pp")) do
        session.prepare("DELETE FROM pp")
      end
      drop = session.prepare("DROP TABLE pp")
      expect_raises(Grant::SQLiteEngine::Query::ConstraintError, "FOREIGN KEY constraint failed") { drop.step }
    end

    context "just past the boundary: SET NULL on a generated key" do
      it "rejects the child assignment" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TABLE pp(a PRIMARY KEY)").step
        session.prepare("CREATE TABLE cc(x, g AS (x) REFERENCES pp ON DELETE SET NULL)").step
        expect_raises(Grant::SQLiteEngine::SQLError, %(cannot UPDATE generated column "g")) do
          session.prepare("DROP TABLE pp")
        end
      end
    end
  end

  describe "#prepare_foreign_keys_with" do
    it "records the generated target on a plan compiled with enforcement off" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TABLE pp(a PRIMARY KEY)").step
      session.prepare("CREATE TABLE cc(x, g AS (x) REFERENCES pp ON DELETE SET NULL)").step
      session.prepare("PRAGMA foreign_keys = OFF").step
      sql = "DROP TABLE pp"
      statement = Grant::SQLiteEngine::SQL::Parser.parse(sql)
      raise "expected DROP" unless statement.is_a?(Grant::SQLiteEngine::SQL::Drop)
      plan = Grant::SQLiteEngine::Query::SchemaPlan.new(session, statement, sql)
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :drop_table)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([%(cannot UPDATE generated column "g")])
    end

    context "at the boundary: a DROP with a malformed key" do
      it "skips an unusable action" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TABLE pp(a PRIMARY KEY)").step
        session.prepare("CREATE TABLE cc(x, g AS (x) REFERENCES pp(missing) ON DELETE SET NULL)").step
        sql = "DROP TABLE pp"
        statement = Grant::SQLiteEngine::SQL::Parser.parse(sql)
        raise "expected DROP" unless statement.is_a?(Grant::SQLiteEngine::SQL::Drop)
        plan = Grant::SQLiteEngine::Query::SchemaPlan.new(session, statement, sql)
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :drop_table)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should be_empty
      end
    end

    context "just past the boundary: the same action with a usable parent key" do
      it "rechecks a statement when enforcement turns on" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TABLE pp(a PRIMARY KEY)").step
        session.prepare("CREATE TABLE cc(x, g AS (x) REFERENCES pp ON DELETE SET NULL)").step
        session.prepare("PRAGMA foreign_keys = OFF").step
        query = session.prepare("DROP TABLE pp")
        session.prepare("PRAGMA foreign_keys = ON").step
        expect_raises(Grant::SQLiteEngine::SQLError, %(cannot UPDATE generated column "g")) { query.step }
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Session do
  describe "#list_of_child_tables" do
    context "at the boundary: one local child" do
      it "collects a temp child once for two rules" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TEMP TABLE p(a PRIMARY KEY)").step
        session.prepare("CREATE TEMP TABLE t(x REFERENCES p, y REFERENCES p)").step
        parent = session.write_table("p", "temp") || raise "missing temp.p"
        session.list_of_child_tables(parent).map(&.name).should eq(["t"])
      end
    end

    context "just past the boundary: only main has children" do
      it "returns an empty list for temp" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TEMP TABLE p(a PRIMARY KEY)").step
        parent = session.write_table("p", "temp") || raise "missing temp.p"
        session.list_of_child_tables(parent).should be_empty
      end
    end

    it "refreshes the correct schema after a same-named child is added and dropped" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TEMP TABLE p(a PRIMARY KEY)").step
      main_parent = session.write_table("p", "main") || raise "missing main.p"
      temp_parent = session.write_table("p", "temp") || raise "missing temp.p"
      session.list_of_child_tables(main_parent).map(&.name).should eq(["c", "k"])
      session.list_of_child_tables(temp_parent).should be_empty
      session.prepare("CREATE TEMP TABLE c(x REFERENCES p, y REFERENCES p)").step
      session.list_of_child_tables(temp_parent).map(&.name).should eq(["c"])
      session.list_of_child_tables(main_parent).map(&.name).should eq(["c", "k"])
      session.prepare("DROP TABLE temp.c").step
      session.list_of_child_tables(temp_parent).should be_empty
      session.list_of_child_tables(main_parent).map(&.name).should eq(["c", "k"])
    end
  end

  describe "#view_in_schema?" do
    context "at the boundary: a main view" do
      it "matches a differently cased name" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE VIEW vp AS SELECT a FROM p").step
        session.view_in_schema?("VP", session.database).should be_true
      end
    end

    context "just past the boundary: a main view queried in temp" do
      it "leaves the name unresolved" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE VIEW vp AS SELECT a FROM p").step
        session.view_in_schema?("vp", session.temp_database!).should be_false
      end
    end

    it "distinguishes a local view from a missing name and a same-named temp table" do
      session = PlanForeignKeyPreparationFixture.session
      session.view_in_schema?("vp", session.database).should be_false
      session.prepare("CREATE VIEW vp AS SELECT a FROM p").step
      session.prepare("CREATE TEMP TABLE vp(a)").step
      session.view_in_schema?("VP", session.database).should be_true
      session.view_in_schema?("vp", session.temp_database!).should be_false
    end
  end

  describe "#prepare" do
    it "rejects assignment to an empty child's generated column while preparing the parent statement" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TABLE source(k PRIMARY KEY, other)").step
      session.prepare("CREATE TABLE target(a, g AS (a) REFERENCES source(k) ON DELETE SET NULL ON UPDATE CASCADE)").step
      session.prepare("UPDATE source SET other = 1").should_not be_nil
      ["UPDATE source SET k = 2 WHERE 0", "DELETE FROM source WHERE 0", "DROP TABLE source"].each do |sql|
        expect_raises(Grant::SQLiteEngine::SQLError, %(cannot UPDATE generated column "g")) do
          session.prepare(sql)
        end
      end
      session.prepare("PRAGMA foreign_keys = OFF").step
      session.prepare("DELETE FROM source WHERE 0").should_not be_nil
    end

    it "resolves foreign keys in the child's schema before stepping a statement or a check" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TEMP TABLE t(x REFERENCES p(a))").step
      expect_raises(Grant::SQLiteEngine::SQLError, "no such table: temp.p") do
        session.prepare("INSERT INTO t VALUES (NULL)")
      end
      session.prepare("PRAGMA temp.foreign_key_check(t)").should_not be_nil
      session.prepare("CREATE TEMP TABLE P(a)").step
      expect_raises(Grant::SQLiteEngine::SQLError, %(foreign key mismatch - "t" referencing "p")) do
        session.prepare("PRAGMA temp.foreign_key_check(t)")
      end
      session.prepare("CREATE UNIQUE INDEX temp.u ON P(a)").step
      session.prepare("PRAGMA temp.foreign_key_check(t)").should_not be_nil
    end

    context "at the boundary: a temp key with its own parent" do
      it "prepares a child insert" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TEMP TABLE p(a PRIMARY KEY)").step
        session.prepare("CREATE TEMP TABLE t(x REFERENCES p(a))").step
        session.prepare("INSERT INTO t VALUES (NULL)").should_not be_nil
      end
    end

    context "just past the boundary: a parent only in main" do
      it "rejects a child delete with zero matches" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TEMP TABLE t(x REFERENCES p(a))").step
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: temp.p") do
          session.prepare("DELETE FROM t WHERE 0")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ParentLookup do
  describe "#generated_target" do
    context "at the boundary: the second target is generated" do
      it "reports the declared name" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TABLE pp(a, b, UNIQUE(a, b))").step
        session.prepare("CREATE TABLE cc(x, y, Gen AS (y), FOREIGN KEY(x, Gen) REFERENCES pp(a, b))").step
        child = session.write_table("cc") || raise "missing cc"
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        lookup = run.parent_lookup(child.list_of_foreign_keys.first, child) || raise "missing pp"
        lookup.generated_target(child).should eq("Gen")
      end
    end

    context "just past the boundary: a generated column beside the key" do
      it "returns nil for an ordinary target" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("CREATE TABLE t(a REFERENCES p, g AS (a))").step
        child = session.write_table("t") || raise "missing t"
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        lookup = run.parent_lookup(child.list_of_foreign_keys.first, child) || raise "missing p"
        lookup.generated_target(child).should be_nil
      end
    end

    it "finds the generated assignment in index order and skips a writable column" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TABLE parent(a, b, PRIMARY KEY(b, a)) WITHOUT ROWID").step
      session.prepare("CREATE TABLE child(x, y, ga AS (x), gb AS (y), FOREIGN KEY(ga, gb) REFERENCES parent(a, b))").step
      child = session.write_table("child") || raise "missing child"
      run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
      lookup = run.parent_lookup(child.list_of_foreign_keys.first, child) || raise "missing parent"
      lookup.generated_target(child).should eq("gb")
      ordinary = session.write_table("k") || raise "missing k"
      writable = run.parent_lookup(ordinary.list_of_foreign_keys.first, ordinary) || raise "missing p"
      writable.generated_target(ordinary).should be_nil
    end
  end

  describe ".for_child" do
    context "at the boundary: a declared local key" do
      it "finds the main parent" do
        session = PlanForeignKeyPreparationFixture.session
        child = session.write_table("k", "main") || raise "missing main.k"
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        Grant::SQLiteEngine::Query::ParentLookup.for_child(run, child.list_of_foreign_keys.first, child).should_not be_nil
      end
    end

    context "just past the boundary: a table with a non-unique parent column" do
      it "rejects the key with the spelling in REFERENCES" do
        session = PlanForeignKeyPreparationFixture.session
        child = session.write_table("c") || raise "missing c"
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        expect_raises(Grant::SQLiteEngine::Query::ForeignKeyMismatch, PlanForeignKeyPreparationFixture::MISMATCH) do
          Grant::SQLiteEngine::Query::ParentLookup.for_child(run, child.list_of_foreign_keys.first, child)
        end
      end
    end

    it "returns nil for an absent local parent and refuses a local view" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TABLE t(x REFERENCES vp(a))").step
      child = session.write_table("t") || raise "missing t"
      rule = child.list_of_foreign_keys.first
      run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
      Grant::SQLiteEngine::Query::ParentLookup.for_child(run, rule, child).should be_nil
      session.prepare("CREATE VIEW vp AS SELECT a FROM p").step
      expect_raises(Grant::SQLiteEngine::Query::ForeignKeyMismatch, %(foreign key mismatch - "t" referencing "vp")) do
        Grant::SQLiteEngine::Query::ParentLookup.for_child(run, rule, child)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteRun do
  describe "#parent_lookup" do
    context "at the boundary: a declared local key" do
      it "reuses the lookup within the statement" do
        session = PlanForeignKeyPreparationFixture.session
        child = session.write_table("k", "main") || raise "missing main.k"
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        rule = child.list_of_foreign_keys.first
        lookup = run.parent_lookup(rule, child) || raise "missing p"
        run.parent_lookup(rule, child).should be(lookup)
      end
    end

    context "just past the boundary: a missing attached parent" do
      it "refuses the missing parent" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("ATTACH ':memory:' AS aux").step
        session.prepare("CREATE TABLE aux.k(y REFERENCES p)").step
        child = session.write_table("k", "aux") || raise "missing aux.k"
        run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
        expect_raises(Grant::SQLiteEngine::SQLError, "no such table: aux.p") do
          run.parent_lookup(child.list_of_foreign_keys.first, child)
        end
      end
    end

    it "finds a declared local key and refuses a missing temp parent before reading rows" do
      session = PlanForeignKeyPreparationFixture.session
      session.prepare("CREATE TEMP TABLE k(y REFERENCES p)").step
      main_child = session.write_table("k", "main") || raise "missing main.k"
      temp_child = session.write_table("k", "temp") || raise "missing temp.k"
      run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
      run.parent_lookup(main_child.list_of_foreign_keys.first, main_child).should_not be_nil
      expect_raises(Grant::SQLiteEngine::SQLError, "no such table: temp.p") do
        run.parent_lookup(temp_child.list_of_foreign_keys.first, temp_child)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe ".new" do
    it "builds a single-row INSERT into the parent, whose parent side C skips" do
      PlanForeignKeyPreparationFixture.insert(PlanForeignKeyPreparationFixture.session, "INSERT INTO p VALUES (1, 2, 3)").should be_a(Grant::SQLiteEngine::Query::InsertPlan)
    end

    context "at the boundary: an upsert DO UPDATE of a column no key names" do
      it "builds the plan" do
        sql = "INSERT INTO p VALUES (1, 2, 3) ON CONFLICT(a) DO UPDATE SET d = 5"
        PlanForeignKeyPreparationFixture.insert(PlanForeignKeyPreparationFixture.session, sql).should be_a(Grant::SQLiteEngine::Query::InsertPlan)
      end
    end

    context "just past the boundary: INSERT OR REPLACE, whose REPLACE delete locates every key naming the table" do
      it "raises C's mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          PlanForeignKeyPreparationFixture.insert(PlanForeignKeyPreparationFixture.session, "INSERT OR REPLACE INTO p VALUES (1, 2, 3)")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdatePlan do
  describe ".new" do
    it "builds an UPDATE of a column no key names (sqlite3FkRequired 0)" do
      PlanForeignKeyPreparationFixture.update(PlanForeignKeyPreparationFixture.session, "UPDATE p SET d = 1 WHERE 0").should be_a(Grant::SQLiteEngine::Query::UpdatePlan)
    end

    context "at the boundary: a child's key column, whose parent key exists" do
      it "builds the plan" do
        PlanForeignKeyPreparationFixture.update(PlanForeignKeyPreparationFixture.session, "UPDATE k SET y = 1 WHERE 0").should be_a(Grant::SQLiteEngine::Query::UpdatePlan)
      end
    end

    context "just past the boundary: the rowid, which k's key names, so every key naming p is located" do
      it "raises C's mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          PlanForeignKeyPreparationFixture.update(PlanForeignKeyPreparationFixture.session, "UPDATE p SET a = 2 WHERE 0")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::DeletePlan do
  describe ".new" do
    it "builds a DELETE from a child whose key has a parent key" do
      PlanForeignKeyPreparationFixture.delete(PlanForeignKeyPreparationFixture.session, "DELETE FROM k WHERE 0").should be_a(Grant::SQLiteEngine::Query::DeletePlan)
    end

    context "at the boundary: foreign keys off" do
      it "builds a DELETE from the parent" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0").should be_a(Grant::SQLiteEngine::Query::DeletePlan)
      end
    end

    context "just past the boundary: foreign keys on, a DELETE from the parent" do
      it "raises C's mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          PlanForeignKeyPreparationFixture.delete(PlanForeignKeyPreparationFixture.session, "DELETE FROM p WHERE 0")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementPlan do
  describe "#prepare_foreign_keys" do
    it "passes once for the session's settings" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM k WHERE 0")
      plan.prepare_foreign_keys(session).should be_nil
    end

    context "at the boundary: a plan built with foreign keys off, run with them still off" do
      it "checks nothing" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0")
        plan.prepare_foreign_keys(session).should be_nil
      end
    end

    context "just past the boundary: foreign keys turned on after the plan was built" do
      it "prepares again and raises C's mismatch, as C's expired statement does" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0")
        session.prepare("PRAGMA foreign_keys = ON").step
        expect_raises(Grant::SQLiteEngine::SQLError, PlanForeignKeyPreparationFixture::MISMATCH) do
          plan.prepare_foreign_keys(session)
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::InsertPlan do
  describe "#prepare_foreign_keys_with" do
    it "records nothing for a single-row INSERT into the parent" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.insert(session, "INSERT INTO p VALUES (1, 2, 3)")
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([] of String)
    end

    context "at the boundary: an upsert DO UPDATE on the rowid, of a column no key names" do
      it "records nothing" do
        session = PlanForeignKeyPreparationFixture.session
        plan = PlanForeignKeyPreparationFixture.insert(session, "INSERT INTO p VALUES (1, 2, 3) ON CONFLICT(a) DO UPDATE SET d = 5")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should eq([] of String)
      end
    end

    context "just past the boundary: the same INSERT inside a trigger body, where no single-row INSERT skips its parent side" do
      it "records the mismatch" do
        session = PlanForeignKeyPreparationFixture.session
        plan = PlanForeignKeyPreparationFixture.insert(session, "INSERT INTO p VALUES (1, 2, 3)")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :trigger_step)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should_not eq([] of String)
        preparation.list_of_messages.should eq([PlanForeignKeyPreparationFixture::MISMATCH])
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdatePlan do
  describe "#prepare_foreign_keys_with" do
    it "records nothing for an UPDATE of a column no key names" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.update(session, "UPDATE p SET d = 1 WHERE 0")
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([] of String)
    end

    context "at the boundary: a child's key column, whose parent key exists" do
      it "records nothing" do
        session = PlanForeignKeyPreparationFixture.session
        plan = PlanForeignKeyPreparationFixture.update(session, "UPDATE k SET y = 1 WHERE 0")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should eq([] of String)
      end
    end

    context "just past the boundary: built with foreign keys off, then prepared with c's key naming the assigned column" do
      it "records the mismatch" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.update(session, "UPDATE p SET b = 2 WHERE 0")
        session.prepare("PRAGMA foreign_keys = ON").step
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should_not be_empty
        preparation.list_of_messages.last.should eq(PlanForeignKeyPreparationFixture::MISMATCH)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::DeletePlan do
  describe "#prepare_foreign_keys_with" do
    it "records nothing for a DELETE from a child whose key has a parent key" do
      session = PlanForeignKeyPreparationFixture.session
      plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM k WHERE 0")
      preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
      plan.prepare_foreign_keys_with(preparation)
      preparation.list_of_messages.should eq([] of String)
    end

    context "at the boundary: a DELETE from the child whose key has no parent key" do
      it "records the child-side mismatch once" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM c WHERE 0")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should eq([PlanForeignKeyPreparationFixture::MISMATCH])
      end
    end

    context "just past the boundary: a DELETE from the parent, with the old-row mask and the check" do
      it "records the mismatch twice" do
        session = PlanForeignKeyPreparationFixture.session
        session.prepare("PRAGMA foreign_keys = OFF").step
        plan = PlanForeignKeyPreparationFixture.delete(session, "DELETE FROM p WHERE 0")
        preparation = Grant::SQLiteEngine::Query::ForeignKeyPreparation.new(session, :statement)
        plan.prepare_foreign_keys_with(preparation)
        preparation.list_of_messages.should_not eq([PlanForeignKeyPreparationFixture::MISMATCH])
        preparation.list_of_messages.should eq([PlanForeignKeyPreparationFixture::MISMATCH, PlanForeignKeyPreparationFixture::MISMATCH])
      end
    end
  end
end
