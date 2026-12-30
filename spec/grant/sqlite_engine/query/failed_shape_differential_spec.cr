require "spec"
require "../../../support/sqlite_engine/failed_write_fixture"

# What a failed write leaves when it holds a value C does not compute, or a
# copy C makes record by record: whether the statement goes alone, or the
# whole transaction with it. Asked of Grant's engine and of C SQLite 3.55.0,
# for each way to fail, with a row written before the statement and without.
private module FailedShapeFixture
  FULL    = "database or disk is full"
  TOO_BIG = "string or blob too big"
  TAKEN   = "UNIQUE constraint failed: t.v"
  # Two pages, where the database may have no page more than it has.
  LONG   = "'#{"x" * 5000}'"
  TABLES = [
    "CREATE TABLE kept (a)", "CREATE TABLE s (a)", "INSERT INTO s VALUES (1), (2), (3)", "CREATE TABLE t (id INTEGER PRIMARY KEY, a, v)",
    "CREATE VIEW doubled AS SELECT a, abs(a) AS size FROM s", "CREATE VIEW joined AS SELECT abs(a) AS size FROM s UNION ALL SELECT a FROM s",
  ]

  # What becomes of a statement that fails at its third row.
  enum Fate : UInt8
    # It is undone, and the transaction goes on.
    Undone
    # The transaction ends, and what it wrote before goes too.
    EndsTheTransaction
    # The two rows written so far stay.
    KeepsItsRows
  end

  # Registers two examples for *statement*, which fails with *error*: in a
  # transaction that wrote a row before, and in one that did not. *left* is
  # what t held before the statement.
  def self.check(description : String, setup : Array(String), statement : String, error : String, fate : Fate, left : Array(String) = [] of String) : Nil
    {"after an earlier write" => ["INSERT INTO kept VALUES (1)"], "as the first write" => [] of String}.each do |place, earlier|
      # COMMIT finds the transaction, or BEGIN finds none.
      after = fate.ends_the_transaction? ? ["BEGIN", "INSERT INTO kept VALUES (2)", "COMMIT"] : ["INSERT INTO kept VALUES (2)", "COMMIT"]
      FailedWriteFixture.check("#{description}, #{place}: #{fate}", TABLES + setup + ["BEGIN"] + earlier, statement, error, {
        "SELECT a FROM kept"     => fate.ends_the_transaction? || earlier.empty? ? ["2"] : ["1", "2"],
        "SELECT a FROM s"        => ["1", "2", "3"],
        "SELECT id, v FROM t"    => fate.keeps_its_rows? ? left + ["1|1", "2|2"] : left,
        "PRAGMA integrity_check" => ["'ok'"],
      }, after)
    end
  end
end

private alias Shapes = FailedShapeFixture

describe "a write that fails while it holds a value C leaves out" do
  full = "PRAGMA max_page_count = 1"

  # Whether the shape gives the statement a way to abort, and with it a
  # statement journal.
  {
    "a"                                             => false,
    "abs(a)"                                        => true,
    "EXISTS (SELECT a FROM s)"                      => false,
    "EXISTS (SELECT abs(a) FROM s)"                 => false,
    "EXISTS (SELECT a FROM s ORDER BY abs(a))"      => false,
    "EXISTS (SELECT abs(a) FROM s ORDER BY abs(a))" => false,
    "EXISTS (SELECT a FROM s WHERE abs(a) > 0)"     => true,
    "EXISTS (SELECT size FROM doubled)"             => false,
    "EXISTS (SELECT sum(a) FROM s)"                 => true,
    "(SELECT a FROM doubled WHERE a = 2)"           => false,
    "(SELECT size FROM doubled WHERE a = 2)"        => true,
    "(SELECT count(*) FROM joined)"                 => false,
    "(SELECT count(*) FROM doubled)"                => false,
    "0 AND abs(a)"                                  => false,
    "1 OR abs(a)"                                   => false,
    "1 AND abs(a)"                                  => true,
    "abs(a) IN ()"                                  => false,
    "abs(a) IN (1)"                                 => true,
  }.each do |shape, has_a_journal|
    describe shape do
      insert = "INSERT INTO t(a, v) SELECT #{shape}, CASE rowid WHEN 3 THEN %s ELSE rowid END FROM s"

      Shapes.check("the database is full", [full], insert % Shapes::LONG, Shapes::FULL, has_a_journal ? Shapes::Fate::Undone : Shapes::Fate::EndsTheTransaction)
      # zeroblob() is a function call, which gives every such statement a journal.
      Shapes.check("a value is too big", [] of String, insert % "zeroblob(1000000001)", Shapes::TOO_BIG, :undone)
      {"ABORT" => Shapes::Fate::Undone, "FAIL" => Shapes::Fate::KeepsItsRows, "ROLLBACK" => Shapes::Fate::EndsTheTransaction}.each do |policy, fate|
        Shapes.check("a key is taken, OR #{policy}", ["CREATE UNIQUE INDEX t_v ON t(v)"], insert.sub("INSERT", "INSERT OR #{policy}") % "1", Shapes::TAKEN, fate)
      end
    end
  end

  describe "an UPDATE" do
    rows = ["INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)", full]
    {"EXISTS (SELECT abs(a) FROM s)" => Shapes::Fate::EndsTheTransaction, "abs(a)" => Shapes::Fate::Undone}.each do |shape, fate|
      Shapes.check("the database is full, #{shape}", rows, "UPDATE t SET a = #{shape}, v = CASE id WHEN 3 THEN #{Shapes::LONG} ELSE v END", Shapes::FULL, fate, ["1|1", "2|2", "3|3"])
    end
  end

  describe "the ORDER BY of a trigger's SELECT" do
    {"SELECT a FROM s ORDER BY abs(a)" => Shapes::Fate::EndsTheTransaction, "SELECT abs(a) FROM s" => Shapes::Fate::Undone}.each do |step, fate|
      Shapes.check("the database is full, #{step}", ["CREATE TRIGGER t_after AFTER INSERT ON t BEGIN #{step}; END", full],
        "INSERT INTO t(a, v) SELECT a, CASE rowid WHEN 3 THEN #{Shapes::LONG} ELSE rowid END FROM s", Shapes::FULL, fate)
    end
  end

  # xferOptimization: C copies the records and looks at no column.
  describe "INSERT ... SELECT * from a table of the same shape" do
    copied = ->(column : String) { ["CREATE TABLE n (id INTEGER PRIMARY KEY, a, v#{column})", "INSERT INTO n VALUES (1, 1, 1), (2, 2, 2), (3, 3, #{Shapes::LONG})", full] }
    [copied.call(""), copied.call(" CHECK (v IS NOT 0)")].each do |setup|
      # A rowid that is taken can abort the copy; OR ROLLBACK leaves no other reason.
      Shapes.check("the database is full, #{setup[0]}", setup, "INSERT INTO t SELECT * FROM n", Shapes::FULL, :undone)
      Shapes.check("the database is full, OR ROLLBACK, #{setup[0]}", setup, "INSERT OR ROLLBACK INTO t SELECT * FROM n", Shapes::FULL, :ends_the_transaction)
    end
  end
end

describe "a full file when Grant keeps an extra statement journal" do
  setup = ["CREATE TABLE kept(a)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a, v)", "INSERT INTO t VALUES (1,1,1),(2,2,2)",
           "CREATE TABLE s(a, b TEXT)", "INSERT INTO s VALUES (1,'abc'),(2,'abd')"]
  insert = "INSERT INTO t(a, v) SELECT s.a, CASE s.a WHEN 2 THEN #{Shapes::LONG} ELSE 1 END FROM s"
  FailedWriteFixture.recovery("a redundant LEFT JOIN", setup, "#{insert} LEFT JOIN t AS r ON r.id=s.a AND abs(s.a)=1")
  FailedWriteFixture.recovery("the same equality on both sides of OR", setup,
    "UPDATE t SET a=abs(a), v=#{Shapes::LONG} WHERE id=1 OR id=1")
  FailedWriteFixture.recovery("an expression index", setup + ["CREATE INDEX sx ON s(abs(a))"], "#{insert} WHERE abs(a)=2")
  FailedWriteFixture.recovery("an indexed LIKE range", setup + ["PRAGMA case_sensitive_like = 1", "CREATE INDEX sb ON s(b)"], "#{insert} WHERE b LIKE 'ab%'")
  FailedWriteFixture.recovery("an aggregate in a discarded ORDER BY", setup,
    "#{insert} WHERE EXISTS (SELECT 1 FROM s AS o WHERE EXISTS (SELECT a FROM t ORDER BY sum(o.a)))")
end
