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
    # Named, the same index pairs with one child column; as an implied
    # PRIMARY KEY it pairs with both, by position (#340).
    "CREATE TABLE e(a, b, PRIMARY KEY(a, a))",
    "INSERT INTO e VALUES (1, 9), (2, 9)",
    "CREATE TABLE ei(x, y, FOREIGN KEY(x, y) REFERENCES e)",
    "CREATE TABLE en(x, y, FOREIGN KEY(x, y) REFERENCES e(a, nosuch))",
    # C keeps two terms of a WITHOUT ROWID key on one column when their
    # collations differ, and drops a term that repeats both.
    "CREATE TABLE w(a, b, PRIMARY KEY(a, a COLLATE NOCASE)) WITHOUT ROWID",
    "INSERT INTO w VALUES ('a', 9)",
    "CREATE TABLE wi(x, y, FOREIGN KEY(x, y) REFERENCES w)",
    "CREATE TABLE v(a, b, PRIMARY KEY(a, b, a)) WITHOUT ROWID",
    "CREATE TABLE vi(x, y, FOREIGN KEY(x, y) REFERENCES v)",
    # The newest usable index is the key.
    "CREATE TABLE o(a, b, UNIQUE(a, a), UNIQUE(b, a))",
    "CREATE UNIQUE INDEX op ON o(a, a) WHERE a > 0",
    "CREATE TABLE oc(x, y, FOREIGN KEY(x, y) REFERENCES o(a, b))",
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

  # Whether *child*, in a column without a type, is a child of the row whose key
  # is *parent* in a table declared with *column*.
  def self.child_of?(column : String, child : Grant::SQLiteEngine::Value, parent : Grant::SQLiteEngine::Value) : Bool
    lookup_for(column, "(a)").child_of?(values(child), values(parent))
  end

  # Whether a parent row of the value *after* keeps the key *before*, in a table
  # declared with *column*.
  def self.same_key?(column : String, before : Grant::SQLiteEngine::Value, after : Grant::SQLiteEngine::Value) : Bool
    lookup_for(column, "").same_key?(values(after), values(before))
  end

  # The look-up of a child whose column names of_type and *parent_columns*.
  private def self.lookup_for(column : String, parent_columns : String) : Grant::SQLiteEngine::Query::ParentLookup
    session = self.session
    {"CREATE TABLE of_type(#{column})", "CREATE TABLE of_child(x REFERENCES of_type#{parent_columns})"}.each do |sql|
      query = session.prepare(sql)
      while query.step
      end
    end
    table = session.write_table("of_child") || raise "no table of_child"
    run = Grant::SQLiteEngine::Query::WriteRun.new(session, [] of Grant::SQLiteEngine::Value)
    Grant::SQLiteEngine::Query::ParentLookup.for_child(run, table.list_of_foreign_keys.first, table) || raise "no parent"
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
        Grant::SQLiteEngine::Query::ParentLookup.new(run, rule, parent, [1, 0], [0_u16, 1_u16], Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey).list_of_parent_positions.should eq([1, 0])
      end
    end

    context "at the boundary: a WITHOUT ROWID key of one column" do
      it "finds the parent row by the primary key" do
        session = ParentLookupFixture.session
        ParentLookupFixture.with_rule(session, "t") do |run, rule, parent|
          lookup = Grant::SQLiteEngine::Query::ParentLookup.new(run, rule, parent, [0], [0_u16], Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey)
          lookup.parent_exists?(ParentLookupFixture.values(1_i64)).should be_true
        end
      end
    end

    context "just past the boundary: a key value no row holds" do
      it "finds no parent row" do
        session = ParentLookupFixture.session
        ParentLookupFixture.with_rule(session, "t") do |run, rule, parent|
          lookup = Grant::SQLiteEngine::Query::ParentLookup.new(run, rule, parent, [0], [0_u16], Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey)
          lookup.parent_exists?(ParentLookupFixture.values(2_i64)).should_not be_true
        end
      end
    end
  end

  describe ".locate" do
    it "takes a WITHOUT ROWID table's INTEGER PRIMARY KEY as the parent key of its own foreign key" do
      ParentLookupFixture.with_lookup("t", &.list_of_parent_positions.should(eq([0])))
    end

    it "takes the newest usable index and pairs its terms in the index's order" do
      ParentLookupFixture.with_lookup("oc") do |lookup|
        lookup.list_of_parent_positions.should eq([1, 0])
        lookup.list_of_child_positions.should eq([1, 0])
      end
    end

    context "at the boundary: PRIMARY KEY(a, a) with no parent columns named" do
      it "pairs its terms with the child columns by position" do
        ParentLookupFixture.with_lookup("ei") do |lookup|
          lookup.list_of_parent_positions.should eq([0, 0])
          lookup.list_of_child_positions.should eq([0, 1])
        end
      end
    end

    context "at the boundary: a REFERENCES name no index term uses" do
      it "pairs both terms with the first child column and never looks the name up" do
        ParentLookupFixture.with_lookup("en", &.list_of_child_positions.should(eq([0, 0])))
      end
    end

    context "at the boundary: a WITHOUT ROWID PRIMARY KEY that repeats a term" do
      it "matches a key of the terms C keeps" do
        ParentLookupFixture.with_lookup("vi") do |lookup|
          lookup.key.should eq(Grant::SQLiteEngine::Query::ParentLookup::Key::PrimaryKey)
          lookup.list_of_parent_positions.should eq([0, 1])
        end
      end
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

    context "at the boundary: a column in two key terms, both values held by one row" do
      it "finds the parent row" do
        ParentLookupFixture.with_lookup("ei", &.parent_exists?(ParentLookupFixture.values(2_i64, 2_i64)).should(be_true))
        ParentLookupFixture.with_lookup("wi", &.parent_exists?(ParentLookupFixture.values("a", "A")).should(be_true))
      end
    end

    context "just past the boundary: a column in two key terms, each value held by another row" do
      it "finds no parent row in either order" do
        ParentLookupFixture.with_lookup("ei", &.parent_exists?(ParentLookupFixture.values(1_i64, 2_i64)).should_not(be_true))
        ParentLookupFixture.with_lookup("ei", &.parent_exists?(ParentLookupFixture.values(2_i64, 1_i64)).should_not(be_true))
        ParentLookupFixture.with_lookup("wi", &.parent_exists?(ParentLookupFixture.values("A", "a")).should_not(be_true))
      end
    end
  end

  describe "#child_of?" do
    it "finds the child whose reference has the parent's type applied" do
      ParentLookupFixture.child_of?("a TEXT UNIQUE", 1042_i64, "1042").should be_true
    end

    context "at the boundary: a real and its text" do
      it "pairs 5.0 with '5.0'" do
        ParentLookupFixture.child_of?("a TEXT UNIQUE", 5.0, "5.0").should be_true
      end
    end

    context "just past the boundary: a parent the look-up does not find" do
      it "is no parent, and NULL has none" do
        ParentLookupFixture.child_of?("a TEXT UNIQUE", 5.0, "5").should_not be_true
        ParentLookupFixture.child_of?("a UNIQUE", 2_i64, "2").should_not be_true
        ParentLookupFixture.child_of?("a UNIQUE", nil, "2").should_not be_true
      end
    end
  end

  describe "#parent_affinity" do
    it "is the parent column's" do
      ParentLookupFixture.with_lookup("t", &.parent_affinity(0_u16).should(eq(Grant::SQLiteEngine::Query::ExpressionAffinity::Integer)))
    end

    context "at the boundary: a parent column without a type" do
      it "is the one that changes no value" do
        ParentLookupFixture.with_lookup("dc", &.parent_affinity(0_u16).should(eq(Grant::SQLiteEngine::Query::ExpressionAffinity::Blob)))
      end
    end

    context "just past the boundary: a term the key does not have" do
      it "raises" do
        ParentLookupFixture.with_lookup("t") { |lookup| expect_raises(IndexError) { lookup.parent_affinity(1_u16) } }
      end
    end
  end

  describe "#child_row_search" do
    it "searches the child table" do
      session = ParentLookupFixture.session
      ParentLookupFixture.with_rule(session, "wi") do |run, rule, parent|
        lookup = Grant::SQLiteEngine::Query::ParentLookup.locate(run, rule, parent)
        lookup.child_row_search(run.table("wi")).path.should eq(Grant::SQLiteEngine::Query::ChildRowSearch::Path::Scan)
      end
    end

    context "at the boundary: a second call" do
      it "is the same search" do
        session = ParentLookupFixture.session
        ParentLookupFixture.with_rule(session, "wi") do |run, rule, parent|
          lookup = Grant::SQLiteEngine::Query::ParentLookup.locate(run, rule, parent)
          lookup.child_row_search(run.table("wi")).should be(lookup.child_row_search(run.table("wi")))
        end
      end
    end

    context "just past the boundary: another look-up of the same key" do
      it "has a search of its own" do
        session = ParentLookupFixture.session
        ParentLookupFixture.with_rule(session, "wi") do |run, rule, parent|
          first, second = Array.new(2) { Grant::SQLiteEngine::Query::ParentLookup.locate(run, rule, parent) }
          first.child_row_search(run.table("wi")).should_not be(second.child_row_search(run.table("wi")))
        end
      end
    end
  end

  describe "#same_key?" do
    it "tells a row that kept its key" do
      ParentLookupFixture.same_key?("a TEXT PRIMARY KEY", "A", "A").should be_true
      ParentLookupFixture.same_key?("a INTEGER PRIMARY KEY", 5_i64, 5_i64).should be_true
    end

    context "at the boundary: another case, in an index that ignores it" do
      it "is the same key, whatever the column's collation" do
        ParentLookupFixture.same_key?("a TEXT, PRIMARY KEY(a COLLATE NOCASE)", "A", "a").should be_true
      end
    end

    context "just past the boundary: another case, in an index that tells it apart" do
      it "is another key, whatever the column's collation" do
        ParentLookupFixture.same_key?("a TEXT COLLATE NOCASE, PRIMARY KEY(a COLLATE BINARY)", "A", "a").should_not be_true
        ParentLookupFixture.same_key?("a INTEGER PRIMARY KEY", 5_i64, 6_i64).should_not be_true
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

    # C compares the stored values with no affinity and refuses these rows (#260);
    # for any other row it uses the parent column's, as the engine always does (#382).
    context "at the boundary: the key value stored as text" do
      it "is its own parent by the key's type" do
        ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, "5"), ParentLookupFixture.values("5")).should(be_true))
      end
    end

    context "at the boundary: a TEXT child value through a UNIQUE index on an INTEGER column" do
      it "is its own parent by the column's type" do
        ParentLookupFixture.with_lookup("u") do |lookup|
          lookup.key.should eq(Grant::SQLiteEngine::Query::ParentLookup::Key::Index)
          lookup.self_reference?(ParentLookupFixture.values(1_i64, 5_i64, "5"), ParentLookupFixture.values("5")).should be_true
          lookup.self_reference?(ParentLookupFixture.values(1_i64, 5_i64, 5_i64), ParentLookupFixture.values(5_i64)).should be_true
        end
      end
    end

    context "just past the boundary: text that is no number" do
      it "is not its own parent" do
        ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, "5x"), ParentLookupFixture.values("5x")).should_not(be_true))
        ParentLookupFixture.with_lookup("u", &.self_reference?(ParentLookupFixture.values(1_i64, 5_i64, "5x"), ParentLookupFixture.values("5x")).should_not(be_true))
      end
    end

    context "just past the boundary: a row whose key differs from the value by one" do
      it "is not its own parent" do
        ParentLookupFixture.with_lookup("t", &.self_reference?(ParentLookupFixture.values(5_i64, 6_i64), ParentLookupFixture.values(6_i64)).should_not(be_true))
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#primary_key_exists?" do
    it "finds the row whose whole primary key is given" do
      ParentLookupFixture.with_rule(ParentLookupFixture.session, "c") do |_, _, parent|
        parent.database.primary_key_exists?(parent.layout, ParentLookupFixture.values(1_i64, 2_i64)).should be_true
      end
    end

    context "at the boundary: a different value for each term on one column" do
      it "compares each term under its own collation" do
        ParentLookupFixture.with_rule(ParentLookupFixture.session, "wi") do |_, _, parent|
          parent.database.primary_key_exists?(parent.layout, ParentLookupFixture.values("a", "A")).should be_true
        end
      end
    end

    context "just past the boundary: a last term no row holds, or a NULL" do
      it "finds no row" do
        ParentLookupFixture.with_rule(ParentLookupFixture.session, "c") do |_, _, parent|
          parent.database.primary_key_exists?(parent.layout, ParentLookupFixture.values(1_i64, 3_i64)).should_not be_true
          parent.database.primary_key_exists?(parent.layout, ParentLookupFixture.values(1_i64, nil)).should_not be_true
        end
      end
    end
  end
end
