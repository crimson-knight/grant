require "spec"
require "../../../support/sqlite_engine/failed_write_fixture"

# What stays and what goes when a statement fails in a transaction, for each
# way to fail and each place where it can happen: the statement itself, a
# trigger it fires, and a trigger that a foreign key action fires. Asked of
# Grant's engine and of C SQLite 3.55.0 (sqlite3VdbeHalt).
#
# Each statement works through 10, 30 and 50, and 30 is the value that fails.
private module FailureUndoes
  TAKEN   = "UNIQUE constraint failed: t.v"
  REFUSED = "FOREIGN KEY constraint failed"
  FULL    = "database or disk is full"
  TOO_BIG = "string or blob too big"
  # Three pages, where the database may have no page more than it has.
  LONG       = "('#{"x" * 6000}' || '#{"x" * 6000}')"
  NO_ROOM    = "PRAGMA max_page_count = 1"
  EVERYTHING = "10,30,50"

  TABLES = [
    "PRAGMA foreign_keys = ON", "CREATE TABLE kept (v)", "CREATE TABLE log (v)", "CREATE TABLE s (v)", "INSERT INTO s VALUES (10), (30), (50)",
    "CREATE TABLE t (id INTEGER PRIMARY KEY, v UNIQUE)", "INSERT INTO t VALUES (9, 30)",
    "CREATE TABLE p (v INTEGER PRIMARY KEY)", "INSERT INTO p VALUES (10), (30), (50)",
    "CREATE TABLE c (v REFERENCES p(v) ON DELETE CASCADE)", "INSERT INTO c VALUES (10), (30), (50)", "CREATE TABLE o (v)",
    "CREATE TABLE q (v INTEGER PRIMARY KEY)", "INSERT INTO q VALUES (10), (50)",
    "CREATE TABLE f (v REFERENCES q(v))", "CREATE TABLE d (v REFERENCES q(v) DEFERRABLE INITIALLY DEFERRED)",
  ]

  # The values of each table after the transaction, for those that differ
  # from what the setup leaves.
  record Left, kept = "1", t = "30", log = "", o = "", p = EVERYTHING, c = EVERYTHING, d = "" do
    def queries : Hash(String, Array(String))
      {"kept" => kept, "t" => t, "log" => log, "o" => o, "p" => p, "c" => c, "f" => "", "d" => d}.to_h do |table, values|
        {"SELECT v FROM #{table} ORDER BY v", values.split(',', remove_empty: true)}
      end
    end
  end

  UNDONE = Left.new
  # The row written before the statement goes with it.
  TRANSACTION_ENDED = Left.new(kept: "")

  # Registers one example: *statement* runs after another write in a
  # transaction, ends with *error*, and COMMIT then succeeds, or finds no
  # transaction.
  def self.check(description : String, setup : Array(String), statement : String, error : String?, left : Left) : Nil
    FailedWriteFixture.check(description, TABLES + setup + ["BEGIN", "INSERT INTO kept VALUES (1)"], statement, error, left.queries,
      left.kept.empty? ? ["BEGIN", "COMMIT"] : ["COMMIT"])
  end

  # Registers one example for a write that breaks a deferred key: COMMIT is
  # refused, the transaction stays open, and it commits once the row is gone.
  def self.check_deferred(description : String, setup : Array(String), statement : String, left : Left) : Nil
    before = TABLES + setup + ["BEGIN", "INSERT INTO kept VALUES (1)", statement]
    FailedWriteFixture.check("#{description}: COMMIT is refused, and every row waits", before, "COMMIT", REFUSED, left.copy_with(d: EVERYTHING).queries)
    FailedWriteFixture.check("#{description}: COMMIT succeeds once the row is gone", before, "COMMIT", REFUSED, left.copy_with(d: "10,50").queries,
      ["DELETE FROM d WHERE v = 30", "COMMIT"])
  end
end

private alias Undoes = FailureUndoes

describe "What a failed statement undoes in a transaction" do
  undone, ended = Undoes::UNDONE, Undoes::TRANSACTION_ENDED

  describe "when the statement itself fails" do
    {"ABORT" => {Undoes::TAKEN, undone}, "FAIL" => {Undoes::TAKEN, Undoes::Left.new(t: "10,30")}, "ROLLBACK" => {Undoes::TAKEN, ended},
     "IGNORE" => {nil, Undoes::Left.new(t: Undoes::EVERYTHING)}, "REPLACE" => {nil, Undoes::Left.new(t: Undoes::EVERYTHING)}}.each do |policy, (error, left)|
      Undoes.check("a key is taken, OR #{policy}", [] of String, "INSERT OR #{policy} INTO t(v) SELECT v FROM s", error, left)
      # The OR clause is for the statement's own columns and keys.
      Undoes.check("a foreign key is broken, OR #{policy}", [] of String, "INSERT OR #{policy} INTO f SELECT v FROM s", Undoes::REFUSED, undone)
      # A statement without a statement journal takes the transaction with it.
      Undoes.check("the database is full, OR #{policy}", [Undoes::NO_ROOM], "INSERT OR #{policy} INTO t(v) SELECT CASE v WHEN 30 THEN #{Undoes::LONG} ELSE v + 1 END FROM s",
        Undoes::FULL, policy == "ABORT" ? undone : ended)
      # zeroblob() is a function call, which gives the statement one.
      Undoes.check("a value is too big, OR #{policy}", [] of String, "INSERT OR #{policy} INTO t(v) SELECT CASE v WHEN 30 THEN zeroblob(1000000001) ELSE v + 1 END FROM s",
        Undoes::TOO_BIG, undone)
    end
    Undoes.check("the database is full for its one row", [Undoes::NO_ROOM], "INSERT INTO t(v) VALUES (#{Undoes::LONG})", Undoes::FULL, ended)
    Undoes.check("a value of its one row is too big", [] of String, "INSERT INTO t(v) VALUES (zeroblob(1000000001))", Undoes::TOO_BIG, ended)
    Undoes.check_deferred("a deferred key is broken", [] of String, "INSERT INTO d SELECT v FROM s", undone)
  end

  # What is left when the program fails at its second row with FAIL, and when
  # the statement does all its work.
  {
    "a trigger" => {
      "CREATE TRIGGER z AFTER INSERT ON o BEGIN %s; INSERT INTO log VALUES (new.v); END", "INSERT INTO o SELECT v FROM s", "new.v",
      Undoes::Left.new(log: "10", o: "10,30"), Undoes::Left.new(log: Undoes::EVERYTHING, o: Undoes::EVERYTHING),
    },
    "a trigger that a foreign key action fires" => {
      "CREATE TRIGGER z AFTER DELETE ON c BEGIN %s; INSERT INTO log VALUES (old.v); END", "DELETE FROM p", "old.v",
      Undoes::Left.new(log: "10", p: "50", c: "50"), Undoes::Left.new(log: Undoes::EVERYTHING, p: "", c: ""),
    },
  }.each do |place, (trigger, statement, value, up_to_there, all)|
    describe "when #{place} fails" do
      {"ABORT" => {Undoes::TAKEN, undone}, "FAIL" => {Undoes::TAKEN, up_to_there.copy_with(t: "10,30")}, "ROLLBACK" => {Undoes::TAKEN, ended},
       "IGNORE" => {nil, all.copy_with(t: Undoes::EVERYTHING)}, "REPLACE" => {nil, all.copy_with(t: Undoes::EVERYTHING)}}.each do |policy, (error, left)|
        Undoes.check("a key is taken, OR #{policy}", [trigger % "INSERT OR #{policy} INTO t(v) VALUES (#{value})"], statement, error, left)
      end
      {"ABORT" => undone, "FAIL" => up_to_there, "ROLLBACK" => ended}.each do |action, left|
        Undoes.check("RAISE(#{action})", [trigger % "SELECT RAISE(#{action}, 'no') WHERE #{value} = 30"], statement, "no", left)
      end
      Undoes.check("RAISE(IGNORE), which ends the trigger's work on that row", [trigger % "SELECT RAISE(IGNORE) WHERE #{value} = 30"], statement, nil,
        all.copy_with(log: "10,50"))
      {"", " OR FAIL"}.each do |policy|
        Undoes.check("a foreign key is broken#{policy}", [trigger % "INSERT#{policy} INTO f VALUES (#{value})"], statement, Undoes::REFUSED, undone)
      end
      Undoes.check_deferred("a deferred key is broken", [trigger % "INSERT INTO d VALUES (#{value})"], statement, all)
      Undoes.check("a value is too big", [trigger % "INSERT INTO kept VALUES (CASE #{value} WHEN 30 THEN zeroblob(1000000001) END)"], statement, Undoes::TOO_BIG, undone)
    end
  end

  # An INSERT that can do nothing but fill the database has no statement
  # journal; a DELETE with a foreign key action always has one.
  describe "when the database is full in a trigger" do
    write = "BEGIN INSERT INTO kept VALUES (CASE %s.v WHEN 30 THEN #{Undoes::LONG} END); %s END"
    Undoes.check("of an INSERT that may not abort", ["CREATE TRIGGER z AFTER INSERT ON o #{write % {"new", ""}}", Undoes::NO_ROOM], "INSERT INTO o SELECT v FROM s", Undoes::FULL, ended)
    Undoes.check("of an INSERT that may abort", ["CREATE TRIGGER z AFTER INSERT ON o #{write % {"new", "SELECT abs(1);"}}", Undoes::NO_ROOM], "INSERT INTO o SELECT v FROM s", Undoes::FULL, undone)
    Undoes.check("that a foreign key action fires", ["CREATE TRIGGER z AFTER DELETE ON c #{write % {"old", ""}}", Undoes::NO_ROOM], "DELETE FROM p", Undoes::FULL, undone)
  end

  describe "when a foreign key action is refused" do
    {"SET DEFAULT finds no parent" => "SET DEFAULT", "RESTRICT finds a child" => "RESTRICT", "NO ACTION finds a child" => "NO ACTION"}.each do |description, action|
      Undoes.check(description, ["CREATE TABLE e (v DEFAULT 77 REFERENCES p(v) ON DELETE #{action})", "INSERT INTO e VALUES (30)"], "DELETE FROM p", Undoes::REFUSED, undone)
    end
  end
end
