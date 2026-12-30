require "../../../support/sqlite_engine/foreign_key_differential"

# When INSERT ... SELECT reads its source, next to C SQLite 3.51.0 (issue
# #380). sqlite3Insert reads a row, inserts it and reads the next one, so a
# foreign key action or a trigger an earlier row fired changes what a later
# row reads. It stores the rows first when INSERT triggers or RETURNING run,
# and when the source reads the table it writes (readsTable).
module InsertReadsWhileWritingScenario
  FOREIGN_KEYS = "PRAGMA foreign_keys = ON"
  PARENT       = "CREATE TABLE p (id INTEGER PRIMARY KEY, v)"

  # Runs *statements* on both, then reads *list_of_tables*.
  def self.check(description : String, statements : Array(String), list_of_tables : Array(String) = ["p", "c"]) : Nil
    ForeignKeyDifferential.check(description, statements + list_of_tables.map { |name| "SELECT * FROM #{name} ORDER BY 1, 2" })
  end
end

private alias Scenario = InsertReadsWhileWritingScenario

describe "An INSERT ... SELECT whose earlier rows change its source, next to C (#380)" do
  {"a rowid source" => "", "a WITHOUT ROWID source" => " WITHOUT ROWID"}.each do |kind, suffix|
    Scenario.check("skips a deleted source row and preserves the other children on #{kind}",
      [Scenario::FOREIGN_KEYS, "CREATE TABLE p (id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT REPLACE, v)#{suffix}",
       "CREATE TABLE c (x INTEGER PRIMARY KEY, p DEFAULT 1 REFERENCES p(id) ON DELETE CASCADE ON UPDATE SET DEFAULT DEFERRABLE INITIALLY DEFERRED, y)#{suffix}",
       "INSERT INTO p VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)", "INSERT INTO c VALUES (1, 2, 1), (2, 1, 2), (3, 2, 3)",
       "REPLACE INTO p SELECT x, y, 5 FROM c", "SELECT changes()"])

    {"CASCADE", "SET NULL", "SET DEFAULT"}.each do |action|
      setup = [Scenario::FOREIGN_KEYS, Scenario::PARENT,
               "CREATE TABLE c (id INTEGER PRIMARY KEY, v, w DEFAULT 7 REFERENCES p (id) ON DELETE #{action})#{suffix}",
               "INSERT INTO p VALUES (2, 0), (7, 7)", "INSERT INTO c VALUES (1, 'first', 2), (2, 'second', 2), (3, 'third', 2)"]
      {"a table"                        => "SELECT w, v FROM c",
       "a table and a WHERE"            => "SELECT w, v FROM c WHERE v <> 'third'",
       "rowids"                         => "SELECT w, v FROM c WHERE id IN (1, 2, 3)",
       "a rowid range"                  => "SELECT w, v FROM c WHERE id > 1",
       "a UNION ALL"                    => "SELECT w, v FROM c WHERE id = 1 UNION ALL SELECT w, v FROM c WHERE id > 1",
       "an empty arm between two reads" => "SELECT w, v FROM c WHERE id = 1 UNION ALL SELECT 0, 0 WHERE 0 UNION ALL SELECT w, v FROM c WHERE id > 1",
       "a UNION"                        => "SELECT w, v FROM c UNION SELECT w, v FROM c",
       "a join"                         => "SELECT a.w, b.v FROM c AS a JOIN c AS b ON b.id = a.id",
       "a LIMIT"                        => "SELECT w, v FROM c LIMIT 2",
      }.each do |source, query|
        Scenario.check("reads #{source} of #{kind} with ON DELETE #{action}", setup + ["INSERT OR REPLACE INTO p #{query}"])
      end
      # C reads a WITHOUT ROWID source backward along its key, where Grant
      # sorts it: which b-tree a query reads, and which way, is #408's.
      if suffix.empty?
        Scenario.check("reads a table in order of #{kind} with ON DELETE #{action}",
          setup + ["INSERT OR REPLACE INTO p SELECT w, v FROM c ORDER BY id DESC"])
      end
      Scenario.check("reads an index of #{kind} with ON DELETE #{action}",
        setup + ["CREATE INDEX cv ON c (v)", "INSERT OR REPLACE INTO p SELECT w, v FROM c WHERE v > 'a'"])
      Scenario.check("reads an index of the changed column of #{kind} with ON DELETE #{action}",
        setup + ["CREATE INDEX cw ON c (w)", "INSERT OR REPLACE INTO p SELECT w, v FROM c WHERE w = 2"])
    end
  end

  describe "an unordered UNION ALL source" do
    setup = ["CREATE TABLE p(id INTEGER PRIMARY KEY, v)"]
    empty = "SELECT 0, 0 WHERE 0 UNION ALL "
    Scenario.check("reaches the last of 500 arms", setup + ["INSERT INTO p #{empty * 499}SELECT 1, 2"], ["p"])
    Scenario.check("refuses 501 arms", setup + ["INSERT INTO p #{empty * 500}SELECT 1, 2"], ["p"])
    Scenario.check("stops before a later error at LIMIT",
      setup + ["INSERT INTO p SELECT 1, 2 UNION ALL SELECT 2, abs(-9223372036854775808) LIMIT 1"], ["p"])
    Scenario.check("reads every arm for ORDER BY",
      setup + ["INSERT INTO p SELECT 1, 2 UNION ALL SELECT 2, abs(-9223372036854775808) ORDER BY 2 LIMIT 1"], ["p"])
    Scenario.check("reopens the first arm after LIMIT stops the previous trigger step",
      setup + ["CREATE TABLE c(x)", "CREATE TRIGGER copy_rows AFTER INSERT ON c BEGIN " \
                                    "INSERT INTO p(id, v, v) SELECT new.x, 1, 9 UNION ALL SELECT new.x + 10, 2, 9 UNION ALL SELECT new.x + 20, 3, 9 LIMIT 2; END",
               "INSERT INTO c VALUES (1), (2)", "SELECT * FROM c ORDER BY x"], ["p"])
  end

  describe "x IN (SELECT column FROM table) over a table the insert changes" do
    {"an index" => "a INTEGER UNIQUE", "no index" => "a INTEGER"}.each do |holder, column|
      Scenario.check("reads the column through #{holder}",
        [Scenario::FOREIGN_KEYS, Scenario::PARENT, "CREATE TABLE c (#{column}, w REFERENCES p (id) ON DELETE CASCADE)",
         "CREATE TABLE s (id INTEGER PRIMARY KEY)", "INSERT INTO p VALUES (1, 0), (2, 0), (3, 0)",
         "INSERT INTO c VALUES (1, 2), (2, 1), (3, 3)", "INSERT INTO s VALUES (1), (2), (3)",
         "INSERT OR REPLACE INTO p SELECT id, id IN (SELECT a FROM c) FROM s"])
    end
  end

  describe "a key declared ON CONFLICT REPLACE" do
    Scenario.check("reads the rows its delete left",
      [Scenario::FOREIGN_KEYS, "CREATE TABLE p (id INTEGER PRIMARY KEY ON CONFLICT REPLACE, v)",
       "CREATE TABLE c (id INTEGER PRIMARY KEY, v, w REFERENCES p (id) ON DELETE CASCADE)",
       "INSERT INTO p VALUES (2, 0)", "INSERT INTO c VALUES (1, 'first', 2), (2, 'second', 2)", "INSERT INTO p SELECT w, v FROM c"])
  end

  describe "a source that reads the written table" do
    self_reference = [Scenario::FOREIGN_KEYS, "CREATE TABLE p (id INTEGER PRIMARY KEY, v, w REFERENCES p (id) ON DELETE CASCADE)",
                      "INSERT INTO p VALUES (1, 'one', NULL), (2, 'two', 1), (3, 'three', 1)", "CREATE VIEW seen AS SELECT id, v FROM p"]
    {
      "itself"               => "SELECT id - 1, v FROM p WHERE id > 1",
      "a subquery"           => "SELECT 1, (SELECT max(v) FROM p)",
      "an IN"                => "SELECT value, 'x' FROM json_each('[1,2,3]') WHERE value IN (SELECT id FROM p)",
      "a view"               => "SELECT id - 1, v FROM seen WHERE id > 1",
      "a WITH"               => "WITH s AS (SELECT * FROM p) SELECT id - 1, v FROM s WHERE id > 1",
      "a subquery in FROM"   => "SELECT id - 1, v FROM (SELECT * FROM p WHERE id > 1)",
      "a later UNION ALL"    => "SELECT 1, 'x' UNION ALL SELECT id + 5, v FROM p",
      "an EXISTS that joins" => "SELECT value, 'x' FROM json_each('[1,2,3]') WHERE EXISTS (SELECT 1 FROM p WHERE p.id = value)",
    }.each do |place, query|
      Scenario.check("is read in full first, through #{place}",
        self_reference + ["INSERT OR REPLACE INTO p (id, v) #{query}"], ["p"])
    end
    Scenario.check("inserts no row of its own", ["CREATE TABLE p (a, b)", "INSERT INTO p VALUES (1, 1), (2, 2)", "INSERT INTO p SELECT a + 10, b FROM p"], ["p"])
  end

  describe "triggers" do
    setup = ["CREATE TABLE p (id INTEGER PRIMARY KEY, v)", "CREATE TABLE c (id INTEGER PRIMARY KEY, v)",
             "INSERT INTO p VALUES (1, 'old'), (2, 'old')", "INSERT INTO c VALUES (1, 'one'), (2, 'two'), (3, 'three')"]
    change = "BEGIN UPDATE c SET v = 'changed'; END"
    Scenario.check("reads the source in full before an INSERT trigger runs",
      setup + ["CREATE TRIGGER r AFTER INSERT ON p #{change}", "INSERT OR REPLACE INTO p SELECT id, v FROM c"])
    Scenario.check("reads the source in full before a BEFORE INSERT trigger runs",
      setup + ["CREATE TRIGGER r BEFORE INSERT ON p #{change}", "INSERT OR REPLACE INTO p SELECT id, v FROM c"])
    Scenario.check("reads what an upsert's UPDATE trigger changed",
      setup + ["CREATE TRIGGER r AFTER UPDATE ON p #{change}",
               "INSERT INTO p SELECT id, v FROM c WHERE true ON CONFLICT (id) DO UPDATE SET v = excluded.v"])
    Scenario.check("reads what a REPLACE's DELETE trigger changed",
      ["PRAGMA recursive_triggers = ON"] + setup + ["CREATE TRIGGER r AFTER DELETE ON p #{change}", "INSERT OR REPLACE INTO p SELECT id, v FROM c"])
    Scenario.check("stops where a trigger deletes the rest of the source",
      ["PRAGMA recursive_triggers = ON"] + setup + ["CREATE TRIGGER r AFTER DELETE ON p BEGIN DELETE FROM c WHERE id > old.id; END", "INSERT OR REPLACE INTO p SELECT id, v FROM c"])
    Scenario.check("reads the rows a trigger adds after the one it is on",
      ["PRAGMA recursive_triggers = ON"] + setup + ["CREATE TRIGGER r AFTER DELETE ON p BEGIN INSERT INTO c VALUES (old.id + 10, 'added'); END",
                                                    "INSERT OR REPLACE INTO p SELECT id, v FROM c"])
    Scenario.check("reads its source in a trigger's step that comes back to itself",
      ["PRAGMA recursive_triggers = ON"] + setup + ["CREATE TABLE go (a)",
                                                    "CREATE TRIGGER r AFTER DELETE ON p WHEN (SELECT count(*) FROM go) < 4 BEGIN INSERT INTO go SELECT id FROM c; REPLACE INTO p SELECT id, v || 'x' FROM c; END",
                                                    "CREATE TRIGGER s AFTER INSERT ON go WHEN new.a = 100 BEGIN REPLACE INTO p SELECT id, v FROM c; END",
                                                    "INSERT INTO go VALUES (100)"], ["p", "c", "go"])
    Scenario.check("reads the source in full for a RETURNING",
      ["PRAGMA recursive_triggers = ON"] + setup + ["CREATE TRIGGER r AFTER DELETE ON p #{change}", "INSERT OR REPLACE INTO p SELECT id, v FROM c RETURNING id, v"])
  end

  describe "a function that fails for a later row" do
    setup = ["CREATE TABLE p (id INTEGER PRIMARY KEY, v NOT NULL)", "CREATE TABLE c (id INTEGER PRIMARY KEY, v)",
             "INSERT INTO c VALUES (1, 1), (2, NULL), (3, -9223372036854775808)"]
    {"ABORT", "FAIL", "ROLLBACK", "IGNORE", "REPLACE"}.each do |policy|
      Scenario.check("reports an earlier row's constraint first, OR #{policy}",
        setup + ["BEGIN", "INSERT INTO p VALUES (9, 9)", "INSERT OR #{policy} INTO p SELECT id, abs(v) FROM c", "COMMIT"])
      Scenario.check("reports the function when the rows are stored first, OR #{policy}",
        setup + ["BEGIN", "INSERT INTO p VALUES (9, 9)", "INSERT OR #{policy} INTO p SELECT id, abs(v) FROM c RETURNING id", "COMMIT"])
    end
  end

  describe "an AUTOINCREMENT table" do
    Scenario.check("gives the keys in the order the rows are read",
      ["CREATE TABLE p (id INTEGER PRIMARY KEY AUTOINCREMENT, v)", "CREATE TABLE c (id INTEGER PRIMARY KEY, v)",
       "INSERT INTO p VALUES (5, 'x')", "INSERT INTO c VALUES (1, 'one'), (2, 'two')", "INSERT INTO p (v) SELECT v FROM c",
       "INSERT INTO p (v) SELECT seq FROM sqlite_sequence", "SELECT * FROM sqlite_sequence"])
  end
end
