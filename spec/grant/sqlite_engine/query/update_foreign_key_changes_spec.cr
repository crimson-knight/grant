require "spec"
require "../../../../src/grant/sqlite_engine"

# What an UPDATE's foreign key code takes as changed, on Grant's engine
# alone: the generated columns that read an assigned column, and what
# sqlite3FkRequired returns (2: update.c deletes the old row before the
# new row's check). without_rowid_foreign_key_differential_spec.cr and
# update_foreign_key_order_differential_spec.cr compare the same shapes
# with C SQLite 3.51.0.
module UpdateForeignKeyChangesFixture
  SCHEMA = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE g(id INTEGER PRIMARY KEY, a, b AS (a + 0), p AS (b) STORED, q, r AS (id + 0))",
    "CREATE TABLE t(id INTEGER NOT NULL PRIMARY KEY, parent TEXT REFERENCES t(id), u UNIQUE, v) WITHOUT ROWID",
    "CREATE TABLE c(x REFERENCES t(u) ON UPDATE CASCADE)",
    # A rowid table whose PRIMARY KEY is not the rowid, named by an
    # implied key with an ON UPDATE action, and a self-reference through
    # its UNIQUE column (design note row 11, #265).
    "CREATE TABLE k(k TEXT PRIMARY KEY, u INTEGER UNIQUE, parent TEXT REFERENCES k(u), v)",
    "CREATE TABLE kc(x REFERENCES k ON UPDATE CASCADE)",
    "CREATE TABLE w(a INTEGER NOT NULL, b, v, PRIMARY KEY(a)) WITHOUT ROWID",
    # A UNIQUE column with REPLACE beside a PRIMARY KEY an implied ON
    # UPDATE CASCADE key names.
    "CREATE TABLE q(k TEXT PRIMARY KEY, r UNIQUE ON CONFLICT REPLACE, v)",
    "CREATE TABLE qc(x REFERENCES q ON UPDATE CASCADE)",
    # A parent whose only key belongs to another table and has no action.
    "CREATE TABLE n(u UNIQUE, v)",
    "CREATE TABLE nc(x REFERENCES n(u))",
    # An index of each kind an UPDATE can change.
    "CREATE TABLE i(id INTEGER PRIMARY KEY, a, b, c, g AS (a + 1))",
    "CREATE INDEX i_a ON i(a)", "CREATE INDEX i_g ON i(g)", "CREATE INDEX i_e ON i(b + 1)",
    "CREATE INDEX i_p ON i(c) WHERE b > 0", "CREATE INDEX i_r ON i(id)",
  ]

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

  def self.table(session : Grant::SQLiteEngine::Query::Session, name : String) : Grant::SQLiteEngine::Query::WriteTable
    session.write_table(name) || raise "no table #{name}"
  end

  # The indexes of i that *decide* picks for an UPDATE of the columns at
  # *list_of_assigned*, in the order of their names.
  def self.indexes_of(list_of_assigned : Array(Int32),
                      & : Grant::SQLiteEngine::Query::UpdateChanges, Grant::SQLiteEngine::Query::Session, Grant::SQLiteEngine::Query::IndexRule -> Bool) : Array(String)
    session = self.session
    table = table(session, "i")
    changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, table, list_of_assigned)
    table.list_of_indexes.select { |rule| yield changes, session, rule }.map(&.layout.entry.object_name).sort!
  end

  # Whether the expression *sql* over i reads a column at *list_of_assigned*.
  def self.reads_changed?(sql : String, list_of_assigned : Array(Int32)) : Bool
    session = self.session
    changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, table(session, "i"), list_of_assigned)
    statement = Grant::SQLiteEngine::SQL::Parser.parse("DELETE FROM i WHERE #{sql}")
    raise "expected DELETE" unless statement.is_a?(Grant::SQLiteEngine::SQL::Delete)
    changes.reads_changed?(statement.where || raise "expected WHERE")
  end

  # Whether C codes a REPLACE delete for *sql*, an UPDATE of q.
  def self.codes_replace?(sql : String, list_of_assigned : Array(Int32)) : Bool
    session = self.session
    statement = Grant::SQLiteEngine::SQL::Parser.parse(sql).as(Grant::SQLiteEngine::SQL::Update)
    Grant::SQLiteEngine::Query::StatementJournal.update_codes_replace?(session, table(session, "q"), statement,
      Grant::SQLiteEngine::Query::ConflictAction::Default, list_of_assigned)
  end
end

describe Grant::SQLiteEngine::Query::WriteTable do
  describe "#list_of_changed_with_generated" do
    it "adds every generated column that reads an assigned column, through another generated column" do
      session = UpdateForeignKeyChangesFixture.session
      UpdateForeignKeyChangesFixture.table(session, "g").list_of_changed_with_generated(session, [1]).should eq([1, 2, 3])
    end

    context "at the boundary: the generated column read by the last one assigned itself" do
      it "adds only the one that reads it" do
        session = UpdateForeignKeyChangesFixture.session
        UpdateForeignKeyChangesFixture.table(session, "g").list_of_changed_with_generated(session, [2]).should eq([2, 3])
      end
    end

    context "at the boundary: the INTEGER PRIMARY KEY, assigned by name or as the rowid" do
      it "adds the generated column that reads it" do
        session = UpdateForeignKeyChangesFixture.session
        table = UpdateForeignKeyChangesFixture.table(session, "g")
        table.list_of_changed_with_generated(session, [0]).should eq([0, 5])
        table.list_of_changed_with_generated(session, [-1]).should eq([-1, 5])
      end
    end

    context "just past the boundary: a column no generated column reads" do
      it "adds nothing" do
        session = UpdateForeignKeyChangesFixture.session
        changed = UpdateForeignKeyChangesFixture.table(session, "g").list_of_changed_with_generated(session, [4])
        changed.should eq([4])
        changed.should_not contain(5)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::UpdateChanges do
  describe ".new" do
    it "takes the SET list's positions with the generated columns that read them" do
      session = UpdateForeignKeyChangesFixture.session
      changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "g"), [1])
      changes.list_of_changed.should eq([1, 2, 3])
      changes.changes_rowid?.should be_false
    end

    context "at the boundary: the rowid assigned by name" do
      it "changes the rowid and the generated column that reads it" do
        session = UpdateForeignKeyChangesFixture.session
        changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "g"), [-1])
        changes.changes_rowid?.should be_true
        changes.list_of_changed.should eq([-1, 5])
      end
    end

    context "just past the boundary: a WITHOUT ROWID table's column outside its key" do
      it "changes neither the rowid nor the primary key" do
        session = UpdateForeignKeyChangesFixture.session
        changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "w"), [1])
        changes.changes_rowid?.should_not be_true
        changes.changes_primary_key?.should_not be_true
      end
    end
  end

  describe "#changes_key?" do
    it "is true when a WITHOUT ROWID table's PRIMARY KEY column is assigned" do
      session = UpdateForeignKeyChangesFixture.session
      Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "w"), [0]).changes_key?.should be_true
    end

    context "at the boundary: a rowid table's INTEGER PRIMARY KEY" do
      it "is true" do
        session = UpdateForeignKeyChangesFixture.session
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "g"), [0]).changes_key?.should be_true
      end
    end

    context "just past the boundary: a rowid table's PRIMARY KEY that is not the rowid" do
      it "is false: the row keeps its rowid" do
        session = UpdateForeignKeyChangesFixture.session
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "k"), [0]).changes_key?.should_not be_true
      end
    end
  end

  describe "#child_modified?" do
    it "is true when the SET list assigns one of the key's child columns" do
      session = UpdateForeignKeyChangesFixture.session
      table = UpdateForeignKeyChangesFixture.table(session, "k")
      Grant::SQLiteEngine::Query::UpdateChanges.new(session, table, [2]).child_modified?(table.list_of_foreign_keys.first).should be_true
    end

    context "at the boundary: the key's only child column among others" do
      it "is true" do
        session = UpdateForeignKeyChangesFixture.session
        table = UpdateForeignKeyChangesFixture.table(session, "k")
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, table, [1, 2, 3]).child_modified?(table.list_of_foreign_keys.first).should be_true
      end
    end

    context "just past the boundary: the parent column the key names" do
      it "is false" do
        session = UpdateForeignKeyChangesFixture.session
        table = UpdateForeignKeyChangesFixture.table(session, "k")
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, table, [1]).child_modified?(table.list_of_foreign_keys.first).should_not be_true
      end
    end
  end

  describe "#parent_modified?" do
    it "is true for an implied key when a PRIMARY KEY column that is not the rowid is assigned" do
      session = UpdateForeignKeyChangesFixture.session
      rule = UpdateForeignKeyChangesFixture.table(session, "kc").list_of_foreign_keys.first
      Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "k"), [0]).parent_modified?(rule).should be_true
    end

    context "at the boundary: a named parent column" do
      it "is true" do
        session = UpdateForeignKeyChangesFixture.session
        rule = UpdateForeignKeyChangesFixture.table(session, "c").list_of_foreign_keys.first
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "t"), [2]).parent_modified?(rule).should be_true
      end
    end

    context "just past the boundary: a column outside the implied key" do
      it "is false" do
        session = UpdateForeignKeyChangesFixture.session
        rule = UpdateForeignKeyChangesFixture.table(session, "kc").list_of_foreign_keys.first
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "k"), [1]).parent_modified?(rule).should_not be_true
      end
    end
  end

  describe "#foreign_key_requirement" do
    it "is DeleteFirst for an UPDATE of a self-reference's child column" do
      session = UpdateForeignKeyChangesFixture.session
      table = UpdateForeignKeyChangesFixture.table(session, "t")
      Grant::SQLiteEngine::Query::UpdateChanges.new(session, table, [1]).foreign_key_requirement(session).should eq(Grant::SQLiteEngine::Query::ForeignKeyRequirement::DeleteFirst)
    end

    context "at the boundary: a parent column whose key has an ON UPDATE action" do
      it "is DeleteFirst, through an implied key to a PRIMARY KEY that is not the rowid too (#265)" do
        session = UpdateForeignKeyChangesFixture.session
        t = UpdateForeignKeyChangesFixture.table(session, "t")
        k = UpdateForeignKeyChangesFixture.table(session, "k")
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, t, [2]).foreign_key_requirement(session).should eq(Grant::SQLiteEngine::Query::ForeignKeyRequirement::DeleteFirst)
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, k, [0]).foreign_key_requirement(session).should eq(Grant::SQLiteEngine::Query::ForeignKeyRequirement::DeleteFirst)
      end
    end

    context "at the boundary: a parent column whose key has no action" do
      it "is Check" do
        session = UpdateForeignKeyChangesFixture.session
        k = UpdateForeignKeyChangesFixture.table(session, "k")
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, k, [1]).foreign_key_requirement(session).should eq(Grant::SQLiteEngine::Query::ForeignKeyRequirement::Check)
      end
    end

    context "just past the boundary: a column no key names, or foreign keys off" do
      it "is None" do
        session = UpdateForeignKeyChangesFixture.session
        t = UpdateForeignKeyChangesFixture.table(session, "t")
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, t, [3]).foreign_key_requirement(session).should eq(Grant::SQLiteEngine::Query::ForeignKeyRequirement::None)
        session.prepare("PRAGMA foreign_keys = OFF").step
        Grant::SQLiteEngine::Query::UpdateChanges.new(session, t, [1]).foreign_key_requirement(session).should_not eq(Grant::SQLiteEngine::Query::ForeignKeyRequirement::DeleteFirst)
      end
    end
  end

  describe "#deletes_old_row_first?" do
    it "is true for DeleteFirst" do
      session = UpdateForeignKeyChangesFixture.session
      changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "t"), [3])
      changes.deletes_old_row_first?(Grant::SQLiteEngine::Query::ForeignKeyRequirement::DeleteFirst).should be_true
    end

    context "at the boundary: Check with a changed key" do
      it "is true (chngKey)" do
        session = UpdateForeignKeyChangesFixture.session
        changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "w"), [0])
        changes.deletes_old_row_first?(Grant::SQLiteEngine::Query::ForeignKeyRequirement::Check).should be_true
      end
    end

    context "just past the boundary: Check with the key kept" do
      it "is false: the old row stays for the new row's check" do
        session = UpdateForeignKeyChangesFixture.session
        changes = Grant::SQLiteEngine::Query::UpdateChanges.new(session, UpdateForeignKeyChangesFixture.table(session, "k"), [1])
        changes.deletes_old_row_first?(Grant::SQLiteEngine::Query::ForeignKeyRequirement::Check).should_not be_true
      end
    end
  end

  describe "#changes_key_of?" do
    it "picks the indexes whose key reads an assigned column, through a generated one too" do
      UpdateForeignKeyChangesFixture.indexes_of([1]) { |changes, _, rule| changes.changes_key_of?(rule) }.should eq(["i_a", "i_g"])
    end

    context "at the boundary: a key that is an expression over the column" do
      it "picks its index" do
        UpdateForeignKeyChangesFixture.indexes_of([2]) { |changes, _, rule| changes.changes_key_of?(rule) }.should eq(["i_e"])
      end
    end

    context "just past the boundary: a column that only a partial index's WHERE reads" do
      it "leaves the partial index out" do
        UpdateForeignKeyChangesFixture.indexes_of([2]) { |changes, _, rule| changes.changes_key_of?(rule) }.should_not contain("i_p")
      end
    end
  end

  describe "#visits_index?" do
    it "picks the indexes whose key changes" do
      UpdateForeignKeyChangesFixture.indexes_of([1]) { |changes, session, rule| changes.visits_index?(session, rule) }.should eq(["i_a", "i_g"])
    end

    context "at the boundary: a column a partial index's WHERE reads" do
      it "picks the partial index too" do
        UpdateForeignKeyChangesFixture.indexes_of([2]) { |changes, session, rule| changes.visits_index?(session, rule) }.should eq(["i_e", "i_p"])
      end
    end

    context "with a row that moves to another key" do
      it "picks every index" do
        UpdateForeignKeyChangesFixture.indexes_of([0]) { |changes, session, rule| changes.visits_index?(session, rule) }
          .should eq(["i_a", "i_e", "i_g", "i_p", "i_r"])
      end
    end

    context "just past the boundary: a column of another index" do
      it "leaves the index out" do
        UpdateForeignKeyChangesFixture.indexes_of([3]) { |changes, session, rule| changes.visits_index?(session, rule) }.should_not contain("i_a")
      end
    end
  end

  describe "#reads_changed?" do
    it "is true for an expression over an assigned column" do
      UpdateForeignKeyChangesFixture.reads_changed?("coalesce(c, a * 2)", [1]).should be_true
    end

    context "at the boundary: the rowid, by each of its names" do
      it "is true when the key is assigned" do
        UpdateForeignKeyChangesFixture.reads_changed?("rowid + 1", [0]).should be_true
        UpdateForeignKeyChangesFixture.reads_changed?("id + 1", [-1]).should be_true
      end
    end

    context "just past the boundary: columns the SET list leaves alone" do
      it "is false" do
        UpdateForeignKeyChangesFixture.reads_changed?("rowid + b + c", [1]).should be_false
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::StatementJournal do
  describe ".update_codes_replace?" do
    it "is true when the SET list assigns the REPLACE index's column" do
      UpdateForeignKeyChangesFixture.codes_replace?("UPDATE q SET r = 1", [1]).should be_true
    end

    context "at the boundary: the PRIMARY KEY an implied ON UPDATE CASCADE key names (sqlite3FkRequired 2)" do
      it "is true: update.c visits every index" do
        UpdateForeignKeyChangesFixture.codes_replace?("UPDATE q SET k = 'b'", [0]).should be_true
      end
    end

    context "just past the boundary: a column no index and no key names" do
      it "is false" do
        UpdateForeignKeyChangesFixture.codes_replace?("UPDATE q SET v = 1", [2]).should_not be_true
      end
    end
  end
end
