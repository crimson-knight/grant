require "spec"
require "../../../support/sqlite_engine/foreign_key_truth"
require "../../../support/sqlite_engine/replace_workload"

# An UPDATE or upsert of a row that refers to itself, while another row loses its
# parent. The row's own reference must neither hide that orphan nor count as
# one (#471, #414). C SQLite 3.51.0 gets some of these wrong, depending on the
# index it reads the child rows through (#382), so each example states the right
# answer and foreign_key_check confirms it.
private module SelfReferenceFixture
  # Registers one example: the last of *list_of_statements* is refused for a
  # foreign key, or accepted, and foreign_key_check agrees. Beside C, any
  # difference is one of the two named ones.
  def self.check(description : String, refused : Bool, list_of_statements : Array(String)) : Nil
    it "#{refused ? "refuses" : "accepts"} #{description}" do
      last_error(list_of_statements).should eq(refused ? ForeignKeyTruth::REFUSED : nil)
      ForeignKeyTruth.check(list_of_statements).should be_nil
      if SQLiteEngineReferenceLibrary.linked?
        result = ReplaceDifferential.run(list_of_statements)
        result.difference.should be_nil
        (result.list_of_named - [refused ? ReplaceDifferential::Named::CKeptAnOrphan : ReplaceDifferential::Named::CRefusedAValidKey]).should be_empty
      end
    end
  end

  # The error of the last statement on Grant's engine; those before it pass.
  private def self.last_error(list_of_statements : Array(String)) : String?
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = ForeignKeyTruth::Session.new(Grant::SQLiteEngine::Database.new(pager))
    list_of_statements.each_with_index do |sql, position|
      query = session.prepare(sql)
      while query.step
      end
    rescue error : Grant::SQLiteEngine::SQLError
      return error.message if position == list_of_statements.size - 1
      raise error
    end
    nil
  end

  # t refers to itself through a, and c refers to t through b. Row 2 refers to
  # itself, and both rows have a child in c.
  def self.tables(index : String?, options : String = "", deferred : String = "") : Array(String)
    list = ["PRAGMA foreign_keys = ON",
            "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(a)#{deferred})#{options}",
            "CREATE TABLE c(x REFERENCES t(b)#{deferred})"]
    list << "CREATE INDEX i ON t#{index}" if index
    list + ["INSERT INTO t VALUES (1, 1, 1, NULL), (2, 2, 2, 2)", "INSERT INTO c VALUES (1), (2)"]
  end
end

private alias Fixture = SelfReferenceFixture

describe "The row an UPDATE changes, when it refers to itself (#382)" do
  {nil, "(d)", "(d, b)", "(b, d)", "(a, d)"}.each do |index|
    {"", " WITHOUT ROWID"}.each do |options|
      describe "#{index ? "with an index on #{index}" : "without an index"}#{options.empty? ? "" : ", WITHOUT ROWID"}" do
        tables = Fixture.tables(index, options)
        Fixture.check("its own key again beside a new key that loses a child", true, tables + ["UPDATE t SET a = 2, b = 7 WHERE id = 2"])
        Fixture.check("both of its keys again", false, tables + ["UPDATE t SET a = 2, b = 2 WHERE id = 2"])
        Fixture.check("a new key its own reference does not follow", true, tables + ["UPDATE t SET a = 7 WHERE id = 2"])
        Fixture.check("a new key its own reference follows", false, tables + ["UPDATE t SET a = 7, d = 7 WHERE id = 2"])
        Fixture.check("a reference to its own old key", true, tables + ["UPDATE t SET a = 7, d = 2 WHERE id = 2"])
        Fixture.check("its own key again when another row refers to it (#471)", false,
          tables + ["UPDATE t SET d = 2 WHERE id = 1", "UPDATE t SET a = 2 WHERE id = 2"])
        Fixture.check("several rows of which the first loses a child", true,
          tables + ["UPDATE t SET a = a, b = CASE id WHEN 1 THEN 7 ELSE b END"])
        Fixture.check("several rows of which the last loses a child", true,
          tables + ["UPDATE t SET d = NULL", "UPDATE t SET d = 1 WHERE id = 1", "UPDATE t SET a = a, b = CASE id WHEN 2 THEN 7 ELSE b END"])
        Fixture.check("a new id beside a lost child", true, tables + ["UPDATE t SET id = 9, a = 2, b = 7 WHERE id = 2"])
        Fixture.check("a new id beside its own key again", false, tables + ["UPDATE t SET id = 9, a = 2 WHERE id = 2"])
        Fixture.check("an upsert that gives its own key again after a row that loses a child", true,
          tables + ["INSERT INTO t(id, a, b) VALUES (1, 1, 7), (2, 2, 2) ON CONFLICT(id) DO UPDATE SET a = excluded.a, b = excluded.b"])
        Fixture.check("an upsert that gives every key again", false,
          tables + ["INSERT INTO t(id, a, b) VALUES (1, 1, 1), (2, 2, 2) ON CONFLICT(id) DO UPDATE SET a = excluded.a, b = excluded.b"])
      end
    end

    describe "in a deferred key, #{index ? "with an index on #{index}" : "without an index"}" do
      tables = Fixture.tables(index, deferred: " DEFERRABLE INITIALLY DEFERRED") + ["BEGIN"]
      Fixture.check("the COMMIT after another statement lost a child", true,
        tables + ["UPDATE t SET b = 7 WHERE id = 1", "UPDATE t SET a = 2 WHERE id = 2", "COMMIT"])
      Fixture.check("the COMMIT once the child has its parent again", false,
        tables + ["UPDATE t SET b = 7 WHERE id = 1", "UPDATE t SET a = 2 WHERE id = 2", "UPDATE t SET b = 1 WHERE id = 1", "COMMIT"])
    end
  end

  describe "that refers to its own rowid" do
    tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, b UNIQUE, d REFERENCES t(id))", "CREATE TABLE c(x REFERENCES t(b))",
              "INSERT INTO t VALUES (1, 1, NULL), (2, 2, 2)", "INSERT INTO c VALUES (2)"]
    Fixture.check("a new rowid its reference does not follow", true, tables + ["UPDATE t SET id = 9 WHERE id = 2"])
    Fixture.check("a new rowid its reference follows", false, tables + ["UPDATE t SET id = 9, d = 9 WHERE id = 2"])
    Fixture.check("a new rowid its reference follows beside a lost child", true, tables + ["UPDATE t SET id = 9, d = 9, b = 7 WHERE id = 2"])
    Fixture.check("its own rowid again beside a lost child", true, tables + ["UPDATE t SET id = 2, b = 7 WHERE id = 2"])
  end

  describe "in a key of two columns whose old reference was an orphan (#414)" do
    {"UNIQUE(b, a)", "UNIQUE(a, b)"}.each do |unique|
      {nil, "CREATE INDEX i ON s(b, a)", "CREATE INDEX i ON s(x, b)"}.each do |index|
        tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE s(a, b, x, #{unique}, FOREIGN KEY(x, b) REFERENCES s(a, b) DEFERRABLE INITIALLY DEFERRED)"]
        tables << index if index
        Fixture.check("the COMMIT that leaves another orphan, #{unique}#{index ? " and #{index.lchop("CREATE ")}" : ""}", true,
          tables + ["BEGIN", "INSERT INTO s VALUES (1, 1, 4)", "INSERT INTO s VALUES (2, 2, 1)", "UPDATE s SET a = 1 WHERE a = 2", "COMMIT"])
      end
    end
  end

  describe "in the random comparison of the release" do
    rows = "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, NULL), (2, 2, 2, NULL), (3, 3, 3, NULL), (4, 4, 4, NULL)"
    children = "INSERT INTO c VALUES (1, 1), (2, 2), (3, 3), (4, 4)"
    Fixture.check("seed 7773152, an UPDATE beside an index with an expression", true,
      ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)", "CREATE INDEX i ON t(d, a + b)",
       "CREATE TABLE c(x REFERENCES t(b) ON DELETE SET NULL, y)", rows, "UPDATE t SET d = 2 WHERE id = 2", children, "UPDATE t SET a = 2, b = 7 WHERE id = 2"])
    Fixture.check("seed 7773492, an upsert whose first row loses a child", true,
      ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT IGNORE, a, b UNIQUE ON CONFLICT FAIL, d REFERENCES t(b) ON DELETE CASCADE)",
       "CREATE UNIQUE INDEX u ON t(a DESC)", "CREATE UNIQUE INDEX i ON t(b, d DESC)", "CREATE TABLE c(x REFERENCES t(a) ON DELETE SET NULL, y)", rows,
       "UPDATE t SET d = 2 WHERE id = 3", "UPDATE t SET d = 4 WHERE id = 4", children,
       "INSERT INTO t(id, a, b, d) VALUES (NULL, 2, NULL, 3), (4, 4, 2, NULL) ON CONFLICT(a) DO UPDATE SET b = (SELECT max(y) FROM c WHERE y >= excluded.id)"])
  end

  describe "after a row of the same statement lost its child in the same table" do
    {nil, "CREATE UNIQUE INDEX i ON t(b, d)"}.each do |index|
      tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(b))"]
      tables << index if index
      # Row 3 refers to row 2, and row 4 to itself.
      tables << "INSERT INTO t VALUES (2, 2, 2, NULL), (4, 4, 4, NULL)" << "INSERT INTO t VALUES (3, 3, 3, 2)" << "UPDATE t SET d = 4 WHERE id = 4"
      name = index ? "with an index on both columns" : "without an index"
      Fixture.check("the UPDATE of both rows #{name}", true, tables + ["UPDATE t SET b = CASE id WHEN 2 THEN NULL ELSE 4 END WHERE id IN (2, 4)"])
      Fixture.check("the upsert of both rows #{name}", true,
        tables + ["INSERT INTO t(a, b) VALUES (2, NULL), (4, 9) ON CONFLICT(a) DO UPDATE SET b = CASE t.id WHEN 2 THEN NULL ELSE 4 END"])
      Fixture.check("the upsert in the other order #{name}", true,
        tables + ["INSERT INTO t(a, b) VALUES (4, 9), (2, NULL) ON CONFLICT(a) DO UPDATE SET b = CASE t.id WHEN 2 THEN NULL ELSE 4 END"])
    end
  end

  describe "in random tables and writes" do
    it "leaves no orphan and refuses no valid statement" do
      (1_u64..1500_u64).compact_map { |seed| ForeignKeyTruth.check(SelfReferenceWorkload.statements(seed)).try { |fault| "seed #{seed}: #{fault}" } }
        .first(5).should eq([] of String)
    end
  end
end
