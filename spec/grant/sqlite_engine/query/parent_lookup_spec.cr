require "spec"
require "../../../../src/grant/sqlite_engine"

# ParentLookup on Grant's engine alone: how it finds a foreign key's
# parent key and parent rows, a WITHOUT ROWID table's PRIMARY KEY among
# them (#253). without_rowid_foreign_key_differential_spec.cr compares the
# same shapes with C SQLite 3.51.0.
module ParentLookupFixture
  SCHEMA = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES t(id)) WITHOUT ROWID",
    "INSERT INTO t VALUES (1, NULL), (5, 5)",
    "CREATE TABLE p(a, b, PRIMARY KEY(a, b)) WITHOUT ROWID",
    "INSERT INTO p VALUES (1, 2)",
    "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p(b, a))",
    "CREATE TABLE n(k TEXT COLLATE NOCASE PRIMARY KEY) WITHOUT ROWID",
    "CREATE TABLE nc(x REFERENCES n(k))",
    "CREATE TABLE m(k TEXT, PRIMARY KEY(k COLLATE NOCASE)) WITHOUT ROWID",
    "INSERT INTO m VALUES ('a')",
    "CREATE TABLE mc(x REFERENCES m(k))",
    "CREATE TABLE mi(x REFERENCES m)",
    # The same PRIMARY KEY on a rowid table, where it is an autoindex (#259).
    "CREATE TABLE r(k TEXT NOT NULL, PRIMARY KEY(k COLLATE NOCASE))",
    "INSERT INTO r VALUES ('a')",
    "CREATE TABLE ri(x REFERENCES r)",
    "CREATE TABLE rc(x REFERENCES r(k))",
    # A self-reference through a UNIQUE index, whose child column is TEXT
    # and whose parent column is INTEGER (#260).
    "CREATE TABLE u(id INTEGER PRIMARY KEY, u INTEGER UNIQUE, parent TEXT REFERENCES u(u))",
    # An index that repeats a column pairs both terms with y (#350).
    "CREATE TABLE d(a, b, UNIQUE(a, a))",
    "CREATE TABLE dc(x, y, FOREIGN KEY(y, x) REFERENCES d(a, b))",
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

  # Yields a run of *session*, the first foreign key of *child* and the
  # table it names.
  def self.with_rule(session : Grant::SQLiteEngine::Query::Session, child : String, & : Grant::SQLiteEngine::Query::WriteRun, Grant::SQLiteEngine::Query::ForeignKeyRule, Grant::SQLiteEngine::Query::WriteTable ->) : Nil
    child_table = session.write_table(child) || raise "no table #{child}"
    rule = child_table.list_of_foreign_keys.first
    parent = session.write_table(rule.parent_table) || raise "no table #{rule.parent_table}"
    session.run_write([] of Grant::SQLiteEngine::Value) do |run|
      yield run, rule, parent
    end
  end

  # The lookup for the first foreign key of *child*, used in the block.
  def self.with_lookup(child : String, & : Grant::SQLiteEngine::Query::ParentLookup ->) : Nil
    session = self.session
    with_rule(session, child) do |run, rule, parent|
      yield Grant::SQLiteEngine::Query::ParentLookup.locate(run, rule, parent)
    end
  end

  def self.values(*list : Grant::SQLiteEngine::Value) : Array(Grant::SQLiteEngine::Value)
    list.to_a.map(&.as(Grant::SQLiteEngine::Value))
  end
end

describe Grant::SQLiteEngine::Query::ParentLookup do
  describe ".new" do
    it "keeps the parent positions it is given, in the key's order" do
      session = ParentLookupFixture.session
      ParentLookupFixture.with_rule(session, "c") do |run, rule, parent|
        Grant::SQLiteEngine::Query::ParentLookup.new(run, rule, parent, [1, 0], Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey).list_of_parent_positions.should eq([1, 0])
      end
    end

    context "at the boundary: a WITHOUT ROWID key of one column" do
      it "finds the parent row by the primary key" do
        session = ParentLookupFixture.session
        ParentLookupFixture.with_rule(session, "t") do |run, rule, parent|
          lookup = Grant::SQLiteEngine::Query::ParentLookup.new(run, rule, parent, [0], Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey)
          lookup.parent_exists?(ParentLookupFixture.values(1_i64)).should be_true
        end
      end
    end

    context "just past the boundary: a key value no row holds" do
      it "finds no parent row" do
        session = ParentLookupFixture.session
        ParentLookupFixture.with_rule(session, "t") do |run, rule, parent|
          lookup = Grant::SQLiteEngine::Query::ParentLookup.new(run, rule, parent, [0], Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey)
          lookup.parent_exists?(ParentLookupFixture.values(2_i64)).should_not be_true
        end
      end
    end
  end

  describe ".locate" do
    it "takes a WITHOUT ROWID table's INTEGER PRIMARY KEY as the parent key of its own foreign key" do
      ParentLookupFixture.with_lookup("t", &.list_of_parent_positions.should(eq([0])))
    end

    context "at the boundary: a PRIMARY KEY that keeps its column's NOCASE collation" do
      it "takes it as the parent key" do
        ParentLookupFixture.with_lookup("nc", &.list_of_parent_positions.should(eq([0])))
      end
    end

    context "at the boundary: a key that names no columns, on a PRIMARY KEY with another collation than its column" do
      it "takes the PRIMARY KEY as it is, as C does" do
        ParentLookupFixture.with_lookup("mi") do |lookup|
          lookup.key.should eq(Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey)
          lookup.parent_exists?(ParentLookupFixture.values("A")).should be_true
        end
      end
    end

    context "at the boundary: a key that names no columns, on a rowid table's PRIMARY KEY with another collation" do
      it "takes the PRIMARY KEY's autoindex as it is, as C does (#259)" do
        ParentLookupFixture.with_lookup("ri") do |lookup|
          lookup.key.should eq(Grant::SQLiteEngine::Query::ParentLookup::Key::Index)
          lookup.parent_exists?(ParentLookupFixture.values("A")).should be_true
          lookup.parent_exists?(ParentLookupFixture.values("b")).should_not be_true
        end
      end
    end

    context "just past the boundary: the rowid table's PRIMARY KEY with its column named" do
      it "raises C's foreign key mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, %(foreign key mismatch - "rc" referencing "r")) do
          ParentLookupFixture.with_lookup("rc") { }
        end
      end
    end

    context "just past the boundary: the same PRIMARY KEY with its column named" do
      it "raises C's foreign key mismatch" do
        expect_raises(Grant::SQLiteEngine::SQLError, %(foreign key mismatch - "mc" referencing "m")) do
          ParentLookupFixture.with_lookup("mc") { }
        end
      end
    end
  end

  describe "#child_key_has_a_null?" do
    it "finds no NULL in a key whose columns all hold a value" do
      ParentLookupFixture.with_lookup("c", &.child_key_has_a_null?(ParentLookupFixture.values(2_i64, 1_i64)).should(be_false))
    end

    context "at the boundary: a NULL only in the column a repeated index term leaves unpaired" do
      it "leaves the key enforced" do
        ParentLookupFixture.with_lookup("dc") do |lookup|
          lookup.list_of_child_positions.should eq([1, 1])
          lookup.child_key_has_a_null?(ParentLookupFixture.values(nil, 5_i64)).should be_false
        end
      end
    end

    context "just past the boundary: a NULL in a paired column" do
      it "finds the NULL" do
        ParentLookupFixture.with_lookup("dc", &.child_key_has_a_null?(ParentLookupFixture.values(5_i64, nil)).should_not(be_false))
        ParentLookupFixture.with_lookup("c", &.child_key_has_a_null?(ParentLookupFixture.values(nil, 1_i64)).should_not(be_false))
        ParentLookupFixture.with_lookup("c", &.child_key_has_a_null?(ParentLookupFixture.values(2_i64, nil)).should_not(be_false))
      end
    end
  end

  describe "#parent_exists?" do
    it "finds the parent row of a self-reference" do
      ParentLookupFixture.with_lookup("t", &.parent_exists?(ParentLookupFixture.values(5_i64)).should(be_true))
    end

    context "at the boundary: a two-column key named in the other order" do
      it "maps each child value to its parent column" do
        ParentLookupFixture.with_lookup("c", &.parent_exists?(ParentLookupFixture.values(2_i64, 1_i64)).should(be_true))
      end
    end

    context "just past the boundary: the same values in the key's own order" do
      it "finds no parent row" do
        ParentLookupFixture.with_lookup("c", &.parent_exists?(ParentLookupFixture.values(1_i64, 2_i64)).should_not(be_true))
      end
    end
  end

  describe "#self_reference?" do
    it "tells a row that is its own parent" do
      ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, 5_i64), ParentLookupFixture.values(5_i64)).should(be_true))
    end

    context "at the boundary: a REAL child value equal to the INTEGER key" do
      it "is its own parent, as C's OP_Ne compares numbers by value" do
        ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, 5.0), ParentLookupFixture.values(5.0)).should(be_true))
      end
    end

    context "just past the boundary: the key value stored as text" do
      it "is not its own parent, as C compares the stored values with no affinity" do
        ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, "5"), ParentLookupFixture.values("5")).should_not(be_true))
      end
    end

    context "just past the boundary: a TEXT child value through a UNIQUE index on an INTEGER column" do
      it "is not its own parent, as C compares the stored values with no affinity (#260)" do
        ParentLookupFixture.with_lookup("u") do |lookup|
          lookup.key.should eq(Grant::SQLiteEngine::Query::ParentLookup::Key::Index)
          lookup.self_reference?(ParentLookupFixture.values(1_i64, 5_i64, "5"), ParentLookupFixture.values("5")).should_not be_true
          lookup.self_reference?(ParentLookupFixture.values(1_i64, 5_i64, 5_i64), ParentLookupFixture.values(5_i64)).should be_true
        end
      end
    end

    context "just past the boundary: a row whose key differs from the value by one" do
      it "is not its own parent" do
        ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, 6_i64), ParentLookupFixture.values(6_i64)).should_not(be_true))
      end
    end
  end
end
