require "spec"
require "../../../../src/grant/sqlite_engine"

# WriteTable's unique indexes on Grant's engine alone: the conflict action of
# each and the order C keeps them in.
# unique_index_order_differential_spec.cr compares the same shapes with C.
module WriteTableFixture
  # A session holding the table `p(a, b, KEYS)` followed by *options*.
  def self.session(keys : String, options : String = "") : Grant::SQLiteEngine::Query::Session
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    query = session.prepare("CREATE TABLE p(a, b, #{keys})#{options}")
    while query.step
    end
    session
  end

  # The number, unique flag and origin of each index in PRAGMA index_list.
  def self.index_list(keys : String, options : String = "") : Array(String)
    Grant::SQLiteEngine::Query::Catalog.rows("pragma_index_list", "p", session(keys, options)).map do |row|
      "#{row[1].to_s.rpartition('_').last} #{row[2]} #{row[3]}"
    end
  end

  # The key columns and conflict action of each index in check order, with
  # "key" for a WITHOUT ROWID table's PRIMARY KEY.
  def self.order(keys : String, options : String = "") : Array(String)
    table = session(keys, options).write_table("p") || raise "no table p"
    table.list_of_rules_in_check_order.map do |rule|
      next "key #{table.primary_key_conflict}" unless rule
      columns = rule.layout.list_of_key_positions.map { |position| table.list_of_columns[position].column_name }
      "#{columns.join} #{rule.conflict}"
    end
  end
end

describe Grant::SQLiteEngine::Query::WriteTable do
  describe ".new" do
    it "lists the newest index first and the REPLACE indexes last" do
      WriteTableFixture.order("UNIQUE(a, a), UNIQUE(a, b) ON CONFLICT REPLACE, UNIQUE(b, a)").should eq(["ba Default", "aa Default", "ab Replace"])
    end

    context "at the boundary: a WITHOUT ROWID PRIMARY KEY and a UNIQUE that both REPLACE" do
      it "keeps the newest of the two first" do
        WriteTableFixture.order("PRIMARY KEY(a, b) ON CONFLICT REPLACE, UNIQUE(a, a) ON CONFLICT REPLACE", " WITHOUT ROWID").should eq(["aa Replace", "key Replace"])
        WriteTableFixture.order("UNIQUE(a, a) ON CONFLICT REPLACE, PRIMARY KEY(a, b) ON CONFLICT REPLACE", " WITHOUT ROWID").should eq(["key Replace", "aa Replace"])
      end
    end

    context "at the boundary: a later constraint on the same columns names the action" do
      it "gives the shared index that action and moves it as C does" do
        WriteTableFixture.order("UNIQUE(a, a), UNIQUE(a, b) ON CONFLICT REPLACE, UNIQUE(a, a) ON CONFLICT REPLACE").should eq(["aa Replace", "ab Replace"])
        WriteTableFixture.order("PRIMARY KEY(a, b), UNIQUE(a, b) ON CONFLICT IGNORE", " WITHOUT ROWID").should eq(["key Ignore"])
      end
    end

    context "just past the boundary: a UNIQUE on the PRIMARY KEY's columns in another order" do
      it "leaves the PRIMARY KEY's own action alone" do
        order = WriteTableFixture.order("UNIQUE(b, a) ON CONFLICT IGNORE, PRIMARY KEY(a, b)", " WITHOUT ROWID")
        order.should eq(["key Default", "ba Ignore"])
        order.should_not contain("key Ignore")
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::Catalog do
  describe ".rows" do
    it "lists the indexes in the order writes and foreign keys read them" do
      WriteTableFixture.index_list("PRIMARY KEY(a, b), UNIQUE(b, a)").should eq(["2 1 u", "1 1 pk"])
    end

    context "at the boundary: a WITHOUT ROWID key that a later constraint makes REPLACE" do
      it "lists the key first, with the number its table's indexes leave free" do
        keys = "PRIMARY KEY(a, b), UNIQUE(a, a) ON CONFLICT REPLACE, UNIQUE(a, b) ON CONFLICT REPLACE"
        WriteTableFixture.index_list(keys, " WITHOUT ROWID").should eq(["1 1 pk", "2 1 u"])
      end
    end

    context "just past the boundary: a table with no index" do
      it "lists nothing" do
        WriteTableFixture.index_list("CHECK (a > 0)").should_not contain("1 1 pk")
      end
    end
  end
end
