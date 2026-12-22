require "spec"
require "../../../support/sqlite_engine/counting_file_system"

private alias Engine = Grant::SQLiteEngine
private alias Query = Grant::SQLiteEngine::Query
private alias Affinity = Grant::SQLiteEngine::Query::ExpressionAffinity
private alias Path = Grant::SQLiteEngine::Query::ChildRowSearch::Path

# ChildRowSearch on Grant's engine alone: which path finds a parent row's child
# rows and how many rows it reads (#468). foreign_key_children_differential_spec.cr
# compares the results with C SQLite 3.51.0.
private module ChildRowSearchFixture
  # The sizes of the child table: the number of rows read must be the same.
  FEW  =    600_u32
  MANY = 60_000_u32

  def self.run(session : Query::Session, sql : String) : Nil
    query = session.prepare(sql)
    while query.step
    end
  end

  def self.open(files : SQLiteEngineCountingFileSystem) : Query::Session
    Query::Session.new(Engine::Database.new(Engine::Pager.open_read_write(files, "children.db")))
  end

  # The first foreign key search of the child table c in a new database made
  # by *list_of_statements*, and a run to search with.
  def self.with_search(list_of_statements : Array(String), & : Query::ChildRowSearch, Query::WriteRun ->) : Nil
    session = open(SQLiteEngineCountingFileSystem.new)
    list_of_statements.each { |sql| run(session, sql) }
    child = session.write_table("c") || raise "no table c"
    rule = child.list_of_foreign_keys.first
    parent = session.write_table(rule.parent_table) || raise "no table #{rule.parent_table}"
    session.run_write([] of Engine::Value) do |run|
      lookup = Query::ParentLookup.locate(run, rule, parent)
      yield lookup.child_row_search(child), run
    end
  end

  def self.path(*statements : String) : Path
    found = Path::Scan
    with_search(statements.to_a) { |search, _| found = search.path }
    found
  end

  # The number of key terms the path seeks with.
  def self.seek_term_count(*statements : String) : Int32
    count = 0
    with_search(statements.to_a) { |search, _| count = search.list_of_seek_terms.size }
    count
  end

  # How many rows of a child table of *count* rows the search for *key*
  # reads, and how many it returns. Two of them refer to parent 2.
  def self.rows_read(count : UInt32, child : String, index : String?, key : Engine::Value) : {UInt32, Int32}
    read = 0_u32
    found = 0
    statements = ["CREATE TABLE p(k INTEGER PRIMARY KEY)", child, fill(count)]
    statements << index if index
    with_search(statements) do |search, run|
      search.each_row_reached(run, [key]) { read += 1 }
      found = search.rows_matching(run, [key]).size
    end
    {read, found}
  end

  # The rows as text: the rowid, or the id a WITHOUT ROWID table is ordered by.
  def self.names(rows : Array({Int64?, Array(Engine::Value)})) : Array(String)
    rows.map { |(rowid, row)| "#{rowid} #{row.inspect}" }
  end

  # The rows of c whose parent has *key*, found by reading all of them.
  def self.scanned(run : Query::WriteRun, key : Array(Engine::Value)) : Array(String)
    child = run.table("c")
    rule = child.list_of_foreign_keys.first
    lookup = Query::ParentLookup.locate(run, rule, run.table(rule.parent_table))
    found = [] of {Int64?, Array(Engine::Value)}
    run.cursor_rows(child) { |rowid, row| found << {rowid, row} if lookup.child_of?(row, key) }
    names(found)
  end

  def self.fill(count : UInt32) : String
    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < #{count}) " \
    "INSERT INTO c(id, x) SELECT i, CASE WHEN i % #{count // 2} = 7 THEN 2 ELSE 1000 + i END FROM n"
  end

  # How many pages of the file *statement* reads on a new connection, with
  # *count* child rows, two of which refer to parent 2.
  def self.pages_read(count : UInt32, statement : String) : Int32
    files = SQLiteEngineCountingFileSystem.new
    session = open(files)
    ["CREATE TABLE p(k INTEGER PRIMARY KEY, v)", "INSERT INTO p VALUES (1, 0), (2, 0), (3, 0)",
     "CREATE TABLE c(id INTEGER PRIMARY KEY, x INTEGER REFERENCES p(k) ON DELETE CASCADE ON UPDATE CASCADE)",
     fill(count), "CREATE INDEX cx ON c(x)"].each { |sql| run(session, sql) }
    session.database.close
    session = open(files)
    run(session, "PRAGMA foreign_keys = ON")
    files.list_of_database_read_offsets.clear
    run(session, statement)
    files.list_of_database_read_offsets.uniq.size
  end
end

private alias Fixture = ChildRowSearchFixture

describe Grant::SQLiteEngine::Query::ChildRowSearch do
  parent = "CREATE TABLE p(k INTEGER PRIMARY KEY)"
  text_parent = "CREATE TABLE p(k TEXT PRIMARY KEY)"
  child = "CREATE TABLE c(id INTEGER PRIMARY KEY, x INTEGER REFERENCES p(k))"
  two_columns = "CREATE TABLE p(a INTEGER, b INTEGER, UNIQUE(a, b))"

  describe ".new" do
    it "chooses the index a key of one column needs" do
      Fixture.path(parent, child, "CREATE INDEX i ON c(x)").should eq(Path::Index)
    end

    context "at the boundary: a UNIQUE index the key fixes whole, beside one it fixes in part" do
      it "chooses the UNIQUE one, though it is older" do
        Fixture.with_search([parent, child, "CREATE UNIQUE INDEX whole ON c(x)", "CREATE INDEX part ON c(x, id)"]) do |search, _|
          search.index.try(&.entry.object_name).should eq("whole")
        end
      end
    end

    context "just past the boundary: an index on an expression of the child column" do
      it "chooses none" do
        Fixture.path(parent, child, "CREATE INDEX i ON c(x + 0)").should_not eq(Path::Index)
      end
    end
  end

  describe "#path" do
    it "is the index on the child column" do
      Fixture.path(parent, child, "CREATE INDEX i ON c(x)").should eq(Path::Index)
      Fixture.path(parent, child, "CREATE INDEX i ON c(x DESC)").should eq(Path::Index)
      Fixture.path(parent, child, "CREATE INDEX i ON c(x, abs(id))").should eq(Path::Index)
    end

    it "is a scan without an index, or when the child column does not lead it" do
      Fixture.path(parent, child).should eq(Path::Scan)
      Fixture.path(parent, child, "CREATE INDEX i ON c(id, x)").should eq(Path::Scan)
      Fixture.path(parent, child, "CREATE INDEX i ON c(abs(x), x)").should eq(Path::Scan)
    end

    it "is the rowid when the child column is the INTEGER PRIMARY KEY" do
      Fixture.path(parent, "CREATE TABLE c(x INTEGER PRIMARY KEY REFERENCES p(k))", "CREATE INDEX i ON c(x)").should eq(Path::Rowid)
    end

    it "is the PRIMARY KEY of a WITHOUT ROWID table that starts with the child column" do
      Fixture.path(parent, "CREATE TABLE c(id, x INTEGER REFERENCES p(k), PRIMARY KEY(x, id)) WITHOUT ROWID").should eq(Path::PrimaryKey)
      Fixture.path(parent, "CREATE TABLE c(id, x INTEGER REFERENCES p(k), PRIMARY KEY(id, x)) WITHOUT ROWID").should eq(Path::Scan)
      Fixture.path(parent, "CREATE TABLE c(id, x INTEGER REFERENCES p(k), PRIMARY KEY(id, x)) WITHOUT ROWID",
        "CREATE INDEX i ON c(x)").should eq(Path::Index)
    end

    it "is an index only when the values to seek can be listed" do
      number_parent = "CREATE TABLE p(k NUMERIC UNIQUE)"
      untyped_parent = "CREATE TABLE p(k UNIQUE)"
      {"REAL", "INTEGER", "NUMERIC"}.each do |type|
        {parent, number_parent, text_parent, untyped_parent}.each do |table|
          Fixture.path(table, "CREATE TABLE c(x #{type} REFERENCES p(k))", "CREATE INDEX i ON c(x)").should eq(Path::Index)
        end
      end
      {"TEXT", "", "BLOB"}.each do |type|
        {text_parent, untyped_parent}.each do |table|
          Fixture.path(table, "CREATE TABLE c(x #{type} REFERENCES p(k))", "CREATE INDEX i ON c(x)").should eq(Path::Index)
        end
        {parent, number_parent}.each do |table|
          Fixture.path(table, "CREATE TABLE c(x #{type} REFERENCES p(k))", "CREATE INDEX i ON c(x)").should eq(Path::Scan)
        end
      end
    end

    it "is an index only with the parent column's collation" do
      nocase = "CREATE TABLE p(k TEXT COLLATE NOCASE PRIMARY KEY)"
      plain = "CREATE TABLE c(x TEXT REFERENCES p(k))"
      Fixture.path(nocase, plain, "CREATE INDEX i ON c(x)").should eq(Path::Scan)
      Fixture.path(nocase, plain, "CREATE INDEX i ON c(x COLLATE NOCASE)").should eq(Path::Index)
      Fixture.path(text_parent, "CREATE TABLE c(x TEXT COLLATE NOCASE REFERENCES p(k))", "CREATE INDEX i ON c(x)").should eq(Path::Scan)
    end

    context "at the boundary: a partial index whose WHERE the key implies" do
      it "is that index" do
        Fixture.path(parent, child, "CREATE INDEX i ON c(x) WHERE x IS NOT NULL").should eq(Path::Index)
      end
    end

    context "just past the boundary: a WHERE the key does not imply" do
      it "is a scan" do
        Fixture.path(parent, child, "CREATE INDEX i ON c(x) WHERE id IS NOT NULL").should_not eq(Path::Index)
        Fixture.path(parent, child, "CREATE INDEX i ON c(x) WHERE id IS NOT NULL").should eq(Path::Scan)
        Fixture.path(parent, child, "CREATE INDEX i ON c(x) WHERE x IS NOT NULL AND id > 5").should eq(Path::Scan)
        Fixture.path(parent, child, "CREATE INDEX i ON c(x) WHERE x > 5").should eq(Path::Scan)
        Fixture.path(parent, child, "CREATE INDEX i ON c(x) WHERE x IS NULL").should eq(Path::Scan)
      end
    end
  end

  describe "#list_of_seek_terms" do
    split_pair = "CREATE TABLE c(x INTEGER, y INTEGER, v, FOREIGN KEY(x, y) REFERENCES p(b, a))"

    it "has every leading column of a key of two columns, in either order" do
      Fixture.seek_term_count(two_columns, split_pair, "CREATE INDEX i ON c(x, y)").should eq(2)
      Fixture.seek_term_count(two_columns, split_pair, "CREATE INDEX i ON c(y, x)").should eq(2)
    end

    context "at the boundary: another column after the first" do
      it "ends there" do
        Fixture.seek_term_count(two_columns, split_pair, "CREATE INDEX i ON c(y, v, x)").should eq(1)
      end
    end

    context "just past the boundary: another column first" do
      it "is empty" do
        Fixture.seek_term_count(two_columns, split_pair, "CREATE INDEX i ON c(v, x, y)").should_not be > 0
      end
    end
  end

  describe "#index" do
    pair = "CREATE TABLE c(x INTEGER, y INTEGER, FOREIGN KEY(x, y) REFERENCES p(a, b))"

    it "is the one that fixes the most columns" do
      Fixture.with_search([two_columns, pair, "CREATE INDEX both ON c(y, x)", "CREATE INDEX one ON c(x)"]) do |search, _|
        search.index.try(&.entry.object_name).should eq("both")
      end
    end

    context "at the boundary: two indexes that fix as many" do
      it "is the newer one" do
        Fixture.with_search([two_columns, pair, "CREATE INDEX older ON c(y, x)", "CREATE INDEX newer ON c(x, y)"]) do |search, _|
          search.index.try(&.entry.object_name).should eq("newer")
        end
      end
    end

    context "just past the boundary: no index fixes a column" do
      it "is none" do
        Fixture.with_search([two_columns, pair]) { |search, _| search.index.should be_nil }
      end
    end
  end

  describe "#each_row_reached" do
    it "reads only the child rows of the key, whatever the size of the table" do
      index = "CREATE INDEX i ON c(x)"
      without_rowid = "CREATE TABLE c(id INTEGER PRIMARY KEY, x INTEGER REFERENCES p(k)) WITHOUT ROWID"
      {Fixture::FEW, Fixture::MANY}.each do |count|
        {child, without_rowid}.each do |table|
          Fixture.rows_read(count, table, index, 2_i64).should eq({2, 2})
        end
      end
    end

    context "at the boundary: a key without a child" do
      it "reads no row" do
        Fixture.rows_read(Fixture::FEW, child, "CREATE INDEX i ON c(x)", 3_i64).should eq({0, 0})
      end
    end

    context "just past the boundary: no path serves the key" do
      it "reads every child row when nothing serves the key" do
        Fixture.rows_read(Fixture::FEW, child, nil, 2_i64).should eq({Fixture::FEW, 2})
        Fixture.rows_read(Fixture::FEW, child, nil, 2_i64).should_not eq({2, 2})
      end
    end
  end

  describe "#rows_matching" do
    it "returns the rows by rowid, not in the order of the index" do
      statements = [parent, "CREATE TABLE c(id INTEGER PRIMARY KEY, x INTEGER REFERENCES p(k), v)", "CREATE INDEX i ON c(x, v)",
                    "INSERT INTO c VALUES (1, 2, 30), (2, 2, 20), (3, 1, 0), (4, 2, 10)"]
      Fixture.with_search(statements) do |search, run|
        search.rows_matching(run, [2_i64.as(Engine::Value)]).map(&.[0]).should eq([1, 2, 4])
      end
    end

    context "at the boundary: a WITHOUT ROWID table with a descending PRIMARY KEY" do
      it "returns the rows of a WITHOUT ROWID table by its PRIMARY KEY" do
        statements = [parent, "CREATE TABLE c(id INTEGER, x INTEGER REFERENCES p(k), v, PRIMARY KEY(id DESC)) WITHOUT ROWID",
                      "CREATE INDEX i ON c(x, v)", "INSERT INTO c VALUES (1, 2, 30), (2, 2, 20), (3, 1, 0), (4, 2, 10)"]
        Fixture.with_search(statements) do |search, run|
          search.path.should eq(Path::Index)
          search.rows_matching(run, [2_i64.as(Engine::Value)]).map(&.[1][0]).should eq([4, 2, 1])
        end
      end
    end

    context "just past the boundary: a row the path reaches that is no child" do
      it "leaves it out" do
        # The rowid 1 is reached for the text '1.0', whose child it is not.
        statements = ["CREATE TABLE p(k TEXT UNIQUE)", "CREATE TABLE c(x INTEGER PRIMARY KEY REFERENCES p(k))", "INSERT INTO c VALUES (1)"]
        Fixture.with_search(statements) do |search, run|
          search.rows_matching(run, ["1".as(Engine::Value)]).size.should eq(1)
          search.rows_matching(run, ["1.0".as(Engine::Value)]).should_not eq(search.rows_matching(run, ["1".as(Engine::Value)]))
        end
      end
    end
  end

  # The search next to reading every row of the child table: the same rows in the
  # same order, for every pair of types and every index.
  context "beside a scan of the child table" do
    values = ["1", "2", "5", "'5'", "5.0", "'5.0'", "'05'", "' 5'", "'5 '", "0.3", "0.30000000000000004", "'0.3'", "1e15", "'1.0e+15'", "9007199254740992",
              "9007199254740993", "9007199254740992.0", "'9007199254740993'", "9e999", "-9e999", "'Inf'", "'-Inf'", "-5", "'-5'", "0", "'0'", "-0.0", "'-0.0'", "'a'",
              "'A'", "'a '", "''", "x'35'", "x''", "'2026-12-22'", "'5e'"]
    types = ["INTEGER", "NUMERIC", "REAL", "TEXT", "TEXT COLLATE NOCASE", "TEXT COLLATE RTRIM", "", "BLOB"]
    shapes = ["CREATE INDEX i ON c(x)", "CREATE INDEX i ON c(x DESC, id)", "CREATE INDEX i ON c(x COLLATE NOCASE)", "CREATE INDEX i ON c(x COLLATE RTRIM)",
              "CREATE INDEX i ON c(x) WHERE x IS NOT NULL"]
    children = values.map_with_index { |value, offset| "(#{(offset * 7) % 37 + 1}, #{value})" }.join(", ")

    types.each do |parent_type|
      it "finds the children of a #{parent_type.empty? ? "untyped" : parent_type} key" do
        list_of_wrong = [] of String
        types.each do |child_type|
          ["CREATE TABLE c(id INTEGER PRIMARY KEY, x #{child_type} REFERENCES p(k))",
           "CREATE TABLE c(id INTEGER, x #{child_type} REFERENCES p(k), PRIMARY KEY(id)) WITHOUT ROWID",
           "CREATE TABLE c(id INTEGER, x #{child_type} REFERENCES p(k), PRIMARY KEY(x, id)) WITHOUT ROWID"].each do |table|
            shapes.each do |shape|
              Fixture.with_search(["CREATE TABLE p(k #{parent_type} UNIQUE)", "INSERT OR IGNORE INTO p VALUES #{values.map { |value| "(#{value})" }.join(", ")}",
                                   table, "INSERT INTO c VALUES #{children}", shape]) do |search, run|
                run.cursor_rows(run.table("p")) do |_, row|
                  reached = Fixture.names(search.rows_matching(run, [row[0]]))
                  scanned = Fixture.scanned(run, [row[0]])
                  list_of_wrong << "#{table}; #{shape}; key #{row[0].inspect}: #{reached} instead of #{scanned}" unless reached == scanned
                end
              end
            end
          end
        end
        list_of_wrong.should eq([] of String)
      end
    end

    it "finds the children of a rowid, and of a key of two columns in either order" do
      pair = "CREATE TABLE c(id INTEGER PRIMARY KEY, x INTEGER, y TEXT, FOREIGN KEY(x, y) REFERENCES p(a, b))"
      Fixture.with_search(["CREATE TABLE p(a TEXT, b, UNIQUE(b, a))", pair, "CREATE INDEX i ON c(x, y)",
                           "INSERT INTO c VALUES (1, 5, '7'), (2, 5, 7), (3, 5, '8'), (4, 6, '7'), (5, NULL, '7'), (6, '5', '7')"]) do |search, run|
        search.path.should eq(Path::Index)
        [{"7", "5"}, {"7", "5.0"}, {"8", "5"}, {"7", "6"}].each do |b, a|
          key = [b.as(Engine::Value), a.as(Engine::Value)]
          Fixture.names(search.rows_matching(run, key)).should eq(Fixture.scanned(run, key))
        end
        search.rows_matching(run, ["7".as(Engine::Value), "5".as(Engine::Value)]).map(&.[0]).should eq([1, 2, 6])
      end
      types.each do |parent_type|
        Fixture.with_search(["CREATE TABLE p(k #{parent_type} UNIQUE)", "INSERT OR IGNORE INTO p VALUES #{values.map { |value| "(#{value})" }.join(", ")}",
                             "CREATE TABLE c(x INTEGER PRIMARY KEY REFERENCES p(k))", "INSERT INTO c VALUES (-5), (0), (1), (5), (9007199254740992), (9007199254740993)"]) do |search, run|
          search.path.should eq(Path::Rowid)
          run.cursor_rows(run.table("p")) do |_, row|
            Fixture.names(search.rows_matching(run, [row[0]])).should eq(Fixture.scanned(run, [row[0]]))
          end
        end
      end
    end
  end

  describe ".stored_values" do
    list = ->(value : Engine::Value, parent_affinity : Affinity, child_affinity : Affinity) do
      Query::ChildRowSearch.stored_values(value, parent_affinity, child_affinity)
    end

    it "is the key itself, and the integer too that a TEXT key writes out" do
      list.call(5_i64, Affinity::Integer, Affinity::Real).should eq([5_i64])
      list.call("a", Affinity::Text, Affinity::Text).should eq(["a"])
      list.call("5", Affinity::Text, Affinity::Blob).should eq(["5", 5_i64])
      list.call("2026-12-22", Affinity::Text, Affinity::Blob).should eq(["2026-12-22"])
    end

    context "at the boundary: the last REAL that is one integer, and a TEXT column under a TEXT key" do
      it "is still listed" do
        list.call(9007199254740991.0, Affinity::Real, Affinity::Integer).should eq([9007199254740991.0])
        list.call("0.3", Affinity::Text, Affinity::Text).should eq(["0.3"])
      end
    end

    context "just past the boundary: more than one stored value can become the key" do
      it "cannot be listed" do
        list.call(9007199254740992.0, Affinity::Real, Affinity::Integer).should be_nil
        list.call(5_i64, Affinity::Integer, Affinity::Text).should be_nil
        {"0.3", "5.0", "05", "Inf"}.each { |text| list.call(text, Affinity::Text, Affinity::Blob).should be_nil }
      end
    end
  end

  describe ".rowid_of" do
    it "is the integer" do
      Query::ChildRowSearch.rowid_of(5_i64).should eq(5_i64)
    end

    context "at the boundary: a real that is whole" do
      it "is its integer" do
        Query::ChildRowSearch.rowid_of(5.0).should eq(5_i64)
      end
    end

    context "just past the boundary: a fraction, and text" do
      it "is none" do
        Query::ChildRowSearch.rowid_of(5.5).should_not eq(5_i64)
        Query::ChildRowSearch.rowid_of("5").should_not eq(5_i64)
      end
    end
  end

  describe ".serves?" do
    it "takes a numeric column under a numeric key" do
      Query::ChildRowSearch.serves?(Affinity::Numeric, Affinity::Real).should be_true
    end

    context "at the boundary: a key that is not numeric" do
      it "takes every column" do
        {Affinity::Text, Affinity::Blob}.each do |parent_affinity|
          {Affinity::Text, Affinity::Blob, Affinity::Integer}.each { |affinity| Query::ChildRowSearch.serves?(parent_affinity, affinity).should be_true }
        end
      end
    end

    context "just past the boundary: a column that keeps text under a numeric key" do
      it "refuses it" do
        {Affinity::Text, Affinity::Blob}.each { |affinity| Query::ChildRowSearch.serves?(Affinity::Integer, affinity).should_not be_true }
      end
    end
  end

  describe "a write of a parent row" do
    {"DELETE"             => "DELETE FROM p WHERE k = 2",
     "a DELETE, no child" => "DELETE FROM p WHERE k = 3",
     "an UPDATE"          => "UPDATE p SET k = 9 WHERE k = 2",
     "a REPLACE"          => "REPLACE INTO p VALUES (2, 1)",
    }.each do |name, statement|
      it "reads a few pages of the child table for #{name}" do
        few = Fixture.pages_read(Fixture::FEW, statement)
        # The b-trees of 60,000 rows are one level deeper.
        Fixture.pages_read(Fixture::MANY, statement).should be <= few + 8
      end
    end
  end
end
