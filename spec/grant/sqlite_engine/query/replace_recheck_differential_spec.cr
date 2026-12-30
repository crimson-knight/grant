require "spec"
require "../../../support/sqlite_engine/replace_differential"

# REPLACE against C SQLite 3.55.0 (#352): the order of
# sqlite3GenerateConstraintChecks, and the recheck after the deletes a REPLACE
# makes ran DELETE triggers or foreign key actions.
module ReplaceRecheckFixture
  ROWS = "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)"

  TABLES = {
    "a rowid table"         => "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
    "a WITHOUT ROWID table" => "CREATE TABLE t(id PRIMARY KEY, a UNIQUE, b UNIQUE) WITHOUT ROWID",
  }

  # What a trigger puts back when the row (2, 2, 2) is replaced.
  BODIES = {
    "the same key"           => "INSERT INTO t VALUES (50, 2, 60)",
    "a different key"        => "INSERT INTO t VALUES (50, 70, 70)",
    "the key of a third row" => "INSERT INTO t VALUES (50, 3, 70)",
    "no key"                 => "INSERT INTO log VALUES ('fired')",
  }

  STATEMENTS = {
    "INSERT OR REPLACE" => "INSERT OR REPLACE INTO t VALUES (9, 2, 9)",
    "REPLACE INTO"      => "REPLACE INTO t VALUES (2, 9, 9)",
    "UPDATE OR REPLACE" => "UPDATE OR REPLACE t SET a = 2 WHERE id = 1",
  }

  WRAPPERS = {
    "on its own"       => {[] of String, [] of String},
    "in a SAVEPOINT"   => {["SAVEPOINT s", "INSERT INTO log VALUES ('before')"], ["INSERT INTO log VALUES ('after')", "RELEASE s"]},
    "in a transaction" => {["BEGIN", "INSERT INTO log VALUES ('before')"], ["INSERT INTO log VALUES ('after')", "COMMIT"]},
  }

  # A DELETE trigger of the table itself, which fires with recursive_triggers.
  def self.with_trigger(table : String, body : String, recursive : Bool, time : String = "AFTER") : Array(String)
    ["PRAGMA recursive_triggers = #{recursive ? "ON" : "OFF"}", table, "CREATE TABLE log(x)", ROWS,
     "CREATE TRIGGER d #{time} DELETE ON t WHEN old.id = 2 BEGIN #{body}; END"]
  end

  # A cascade that deletes a child row, whose DELETE trigger writes the table
  # although recursive_triggers is off.
  def self.with_cascade(table : String, body : String) : Array(String)
    ["PRAGMA foreign_keys = ON", table, "CREATE TABLE log(x)", ROWS,
     "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)", "INSERT INTO c VALUES (2)",
     "CREATE TRIGGER d AFTER DELETE ON c BEGIN #{body}; END"]
  end

  # Registers one example: the last of *list_of_statements* fails with *error*,
  # or with none for nil, in C and in the engine.
  def self.fails_with(description : String, error : String?, list_of_statements : Array(String)) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      ReplaceDifferential.last_errors(list_of_statements).should eq({error, error})
    end
  end
end

describe "REPLACE rechecks its keys as C SQLite 3.55.0 does (#352)" do
  describe "the scripts of the issue" do
    ReplaceDifferential.check("a delete trigger puts the key back with recursive_triggers", [
      "CREATE TABLE p(a UNIQUE)",
      "CREATE TRIGGER t AFTER DELETE ON p BEGIN INSERT INTO p VALUES (old.a); END",
      "PRAGMA recursive_triggers = ON",
      "INSERT INTO p VALUES (1)",
      "INSERT OR REPLACE INTO p VALUES (1)",
    ])
    ReplaceDifferential.check("a cascade fires a trigger that takes the new row's rowid", [
      "CREATE TABLE p(a UNIQUE)",
      "CREATE TABLE c(x REFERENCES p(a) ON DELETE CASCADE)",
      "CREATE TRIGGER t AFTER DELETE ON c BEGIN INSERT INTO p VALUES (9); END",
      "PRAGMA foreign_keys = ON",
      "INSERT INTO p VALUES (1), (2)",
      "INSERT INTO c VALUES (1)",
      "INSERT OR REPLACE INTO p VALUES (1)",
    ])
  end

  ReplaceRecheckFixture::TABLES.each do |table_kind, table|
    ReplaceRecheckFixture::STATEMENTS.each do |statement_kind, statement|
      describe "#{statement_kind} on #{table_kind}" do
        ReplaceRecheckFixture::BODIES.each do |body_kind, body|
          ReplaceRecheckFixture::WRAPPERS.each do |wrapper_kind, wrapper|
            before, after = wrapper
            ReplaceDifferential.check("a trigger puts back #{body_kind}, #{wrapper_kind}",
              ReplaceRecheckFixture.with_trigger(table, body, recursive: true) + before + [statement] + after)
            # #376: the third row's key fails inside the cascade, whose rows
            # the engine has counted in total_changes() by then.
            ReplaceDifferential.check("a cascade's trigger puts back #{body_kind}, #{wrapper_kind}",
              ReplaceRecheckFixture.with_cascade(table, body) + before + [statement] + after,
              compares_total_changes: body_kind != "the key of a third row")
          end
          ReplaceDifferential.check("a BEFORE trigger puts back #{body_kind}",
            ReplaceRecheckFixture.with_trigger(table, body, recursive: true, time: "BEFORE") + [statement])
          ReplaceDifferential.check("a trigger that would put back #{body_kind} stays out with recursive_triggers off",
            ReplaceRecheckFixture.with_trigger(table, body, recursive: false) + [statement])
        end
      end
    end
  end

  describe "conflict clauses in the table" do
    ReplaceDifferential.check("ON CONFLICT REPLACE of a UNIQUE column", [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE)",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO t VALUES (50, old.a); END",
      "INSERT INTO t VALUES (1, 1), (2, 2)",
      "INSERT INTO t VALUES (3, 1)",
      "INSERT INTO t SELECT 4, 2",
    ])
    ReplaceDifferential.check("ON CONFLICT REPLACE of the rowid waits for the ABORT index", [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE)",
      "CREATE TABLE log(x)",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END",
      "INSERT INTO t VALUES (1, 1), (2, 2)",
      "INSERT INTO t VALUES (1, 2)",
      "INSERT INTO t VALUES (1, 9)",
      "INSERT OR IGNORE INTO t VALUES (1, 8)",
    ])
    ReplaceDifferential.check("ON CONFLICT REPLACE of a WITHOUT ROWID table's key", [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(k PRIMARY KEY ON CONFLICT REPLACE, a) WITHOUT ROWID",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO t VALUES (old.k, 'back'); END",
      "INSERT INTO t VALUES (1, 1), (2, 2)",
      "INSERT INTO t VALUES (1, 9)",
      "UPDATE t SET k = 2 WHERE k = 1",
    ])
    # The recheck takes every key the statement checks, not the REPLACE ones alone.
    taken = [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE ON CONFLICT REPLACE)",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO t VALUES (50, 7, 99); END",
      "INSERT INTO t VALUES (1, 1, 1)",
      "INSERT INTO t VALUES (2, 7, 1)",
    ]
    ReplaceDifferential.check("an ABORT index is checked again, and refuses the key a trigger took", taken)
    ReplaceRecheckFixture.fails_with("names the ABORT index a trigger took", "UNIQUE constraint failed: t.a", taken)
  end

  describe "partial and expression indexes" do
    ["b > 1", "b > 5"].each do |where|
      ReplaceDifferential.check("a partial index on rows WHERE #{where}", [
        "PRAGMA recursive_triggers = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b)",
        "CREATE UNIQUE INDEX i ON t(a) WHERE #{where}",
        "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO t VALUES (50, old.a, old.b); END",
        "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
        "INSERT OR REPLACE INTO t VALUES (3, 2, 2)",
        "INSERT OR REPLACE INTO t VALUES (2, 1, 9)",
        "UPDATE OR REPLACE t SET a = 2, b = 9 WHERE id = 1",
      ])
    end
    ReplaceDifferential.check("an index on an expression", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT)",
      "CREATE UNIQUE INDEX i ON t(lower(a))",
      "CREATE TABLE c(x REFERENCES t(id) ON DELETE CASCADE)",
      "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO t VALUES (50, 'X'); END",
      "INSERT INTO t VALUES (1, 'a'), (2, 'x')",
      "INSERT INTO c VALUES (2)",
      "INSERT OR REPLACE INTO t VALUES (3, 'X')",
    ])
  end

  describe "the order of the checks" do
    ReplaceDifferential.check("the rowid's REPLACE deletes before an index's", [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE log(x)",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END",
      "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)",
      "INSERT OR REPLACE INTO t VALUES (1, 2, 3)",
      "SELECT x FROM log ORDER BY rowid",
    ])
    # Constraints on the same columns share one index, and the later clause
    # that makes it REPLACE decides its place among the REPLACE keys. The log
    # shows which row each key deleted first.
    {
      "two REPLACE keys"                                => "a UNIQUE ON CONFLICT REPLACE, b UNIQUE ON CONFLICT REPLACE, id PRIMARY KEY",
      "a key a later constraint makes REPLACE"          => "a UNIQUE, b UNIQUE ON CONFLICT REPLACE, id PRIMARY KEY, UNIQUE(a) ON CONFLICT REPLACE",
      "a PRIMARY KEY older than the other REPLACE keys" => "id PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT REPLACE, b UNIQUE ON CONFLICT REPLACE",
      "a PRIMARY KEY a later constraint makes REPLACE"  => "id PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, b UNIQUE, UNIQUE(id) ON CONFLICT REPLACE",
      "an INTEGER PRIMARY KEY among REPLACE keys"       => "id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT REPLACE, b UNIQUE ON CONFLICT REPLACE",
    }.each do |description, columns|
      ["", " WITHOUT ROWID"].each do |without_rowid|
        ReplaceDifferential.check("#{description}#{without_rowid}", [
          "PRAGMA recursive_triggers = ON",
          "CREATE TABLE t(#{columns})#{without_rowid}",
          "CREATE TABLE log(id)",
          "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END",
          "INSERT INTO t(id, a, b) VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3), (4, 4, 4)",
          "INSERT INTO t(id, a, b) VALUES (1, 2, 3)",
          "SELECT rowid, id FROM log ORDER BY rowid",
          "INSERT OR REPLACE INTO t(id, a, b) VALUES (4, 9, 1), (9, 4, 3)",
          "SELECT rowid, id FROM log ORDER BY rowid",
          "UPDATE t SET a = 20, b = 20",
          "SELECT rowid, id FROM log ORDER BY rowid",
        ])
      end
    end
    ReplaceDifferential.check("the rowid waits for the index the first upsert clause targets", [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE log(x)",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END",
      "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)",
      "INSERT OR REPLACE INTO t VALUES (1, 9, 2) ON CONFLICT(a) DO NOTHING",
      "INSERT OR REPLACE INTO t VALUES (1, 3, 9) ON CONFLICT(a) DO UPDATE SET b = 30",
      "INSERT OR REPLACE INTO t VALUES (1, 3, 2) ON CONFLICT(b) DO NOTHING ON CONFLICT(a) DO NOTHING",
      "SELECT x FROM log ORDER BY rowid",
    ])
    ReplaceDifferential.check("NOT NULL's second pass goes in column order", [
      "CREATE TABLE t(a NOT NULL DEFAULT NULL, b, c NOT NULL AS (b + 1), d NOT NULL DEFAULT 4)",
      "INSERT OR REPLACE INTO t(a, b) VALUES (NULL, NULL)",
      "INSERT OR REPLACE INTO t(a, b, d) VALUES (1, 2, NULL)",
      "INSERT OR REPLACE INTO t(a, b, d) VALUES (1, NULL, NULL)",
    ])
    ReplaceDifferential.check("a STRICT table reports the rowid before a value of the wrong type", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT) STRICT",
      "INSERT INTO t VALUES (1, 1)",
      "INSERT INTO t VALUES (1, 'x')",
      "INSERT OR IGNORE INTO t VALUES (1, 'x')",
      "INSERT OR REPLACE INTO t VALUES (1, 'x')",
      "INSERT INTO t VALUES (2, 'x')",
      "CREATE TABLE k(id INTEGER PRIMARY KEY, a INT CHECK (a > 0)) STRICT",
      "INSERT INTO k VALUES (1, 1)",
      "INSERT INTO k VALUES (1, 'x')",
    ])
    ReplaceDifferential.check("an UPDATE passes a CHECK that reads none of its columns", [
      "UPDATE t SET b = 2",
      "UPDATE t SET a = a",
      "UPDATE t SET id = -4",
    ], [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, CHECK (a > 0), CHECK (id > 0))",
      "PRAGMA ignore_check_constraints = ON",
      "INSERT INTO t VALUES (1, -1, 1)",
      "PRAGMA ignore_check_constraints = OFF",
    ])
  end

  describe "an UPDATE's own row" do
    # An UPDATE's own key always passes, and any other row's key is always
    # refused: the recheck reads the rowid of the entry it finds.
    ReplaceDifferential.check("passes when the first checks read another row last", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
      "UPDATE OR REPLACE t SET a = 2, b = 1 WHERE id = 1",
      "UPDATE OR REPLACE t SET a = 1, b = 2 WHERE id = 1",
    ])
    duplicate = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO t VALUES (9, 77, 2); END",
      "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
      "INSERT INTO c VALUES (2)",
      "UPDATE OR REPLACE t SET a = 1, b = 2 WHERE id = 1",
    ]
    ReplaceDifferential.check("hides no duplicate when the first checks read that row last", duplicate)
    ReplaceRecheckFixture.fails_with("names the key of that duplicate", "UNIQUE constraint failed: t.b", duplicate)
    own_row = [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, x)",
      "CREATE INDEX ex ON t(abs(x))",
      "CREATE UNIQUE INDEX ub ON t(b)",
      "CREATE TRIGGER r AFTER DELETE ON t BEGIN SELECT 1; END",
    ]
    ReplaceDifferential.check("passes when an index is computed from an expression", own_row + [
      "DROP INDEX ub",
      "CREATE UNIQUE INDEX ua ON t(a)",
      "CREATE UNIQUE INDEX ub ON t(b)",
      "INSERT INTO t VALUES (1, 1, 1, 1), (4, 4, 4, 4)",
      "UPDATE OR REPLACE t SET a = 4, b = 1, x = 1 WHERE id = 1",
    ])
    moved = own_row + ["INSERT INTO t VALUES (1, 1, 1, 7), (4, 4, 4, 4)", "UPDATE OR REPLACE t SET id = 4 WHERE id = 1"]
    ReplaceDifferential.check("passes when the rowid's REPLACE did not wait", moved)
    ReplaceRecheckFixture.fails_with("gives no error when the rowid's REPLACE did not wait", nil, moved)
    # C's OP_Ne for the first key column jumps to "recheck passed", so it
    # refuses the other row only when every column before the last is the same.
    describe "in a WITHOUT ROWID table with a key of two columns" do
      with_key = ->(key : String) do
        [
          "PRAGMA foreign_keys = ON",
          "CREATE TABLE t(p, q, a UNIQUE, PRIMARY KEY(p, q)) WITHOUT ROWID",
          "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
          "CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT INTO t VALUES (#{key}, 2); END",
          "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
          "INSERT INTO c VALUES (2)",
          "UPDATE OR REPLACE t SET a = 2 WHERE p = 1",
        ]
      end
      ReplaceDifferential.check_named("refuses a row whose first column differs, which C stores", :c_stored_a_duplicate, with_key.call("9, 1"))
      ReplaceDifferential.check_named("refuses a row whose columns both differ, which C stores", :c_stored_a_duplicate, with_key.call("9, 9"))
      ReplaceDifferential.check("refuses a row whose last column differs, as C does", with_key.call("1, 9"))
      if SQLiteEngineReferenceLibrary.linked?
        it "gives no error from C and the engine's own" do
          ReplaceDifferential.last_errors(with_key.call("9, 1")).should eq({nil, "UNIQUE constraint failed: t.a"})
        end
      end
    end
    ReplaceDifferential.check("is compared under a WITHOUT ROWID key's collation", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(k TEXT COLLATE NOCASE PRIMARY KEY, a UNIQUE) WITHOUT ROWID",
      "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
      "INSERT INTO t VALUES ('a', 1), ('b', 2)",
      "UPDATE OR REPLACE t SET k = 'A', a = 2 WHERE k = 'a'",
    ])
    ReplaceDifferential.check("is skipped when a cascade deleted it", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, p REFERENCES t(a) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)",
      "UPDATE OR REPLACE t SET a = 2 WHERE id = 1",
    ])
    ReplaceDifferential.check("keeps the values the statement read when a cascade changed it", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, p REFERENCES t(a) ON DELETE SET NULL)",
      "INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)",
      "UPDATE OR REPLACE t SET a = 2 WHERE id = 1",
    ])
  end

  describe "an index the SET list does not name" do
    # The cascade sets p to NULL and the UPDATE writes back the p it read. A
    # changed parent key of the table's own foreign key makes it write every
    # index again (sqlite3FkRequired).
    ReplaceDifferential.check("stays right for the row a cascade changed", [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, p REFERENCES t(a) ON DELETE SET NULL)",
      "CREATE INDEX plain_p ON t(p)",
      "INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)",
      "UPDATE OR REPLACE t SET a = 2 WHERE id = 1",
      "SELECT * FROM t INDEXED BY plain_p WHERE p = 2",
    ])
  end

  ReplaceDifferential.check_named("a row whose parent goes inside a SAVEPOINT is refused; C stores it and damages an index (#422)", :c_kept_an_orphan, [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(id UNIQUE, a UNIQUE, b UNIQUE ON CONFLICT FAIL, d REFERENCES t(id) ON DELETE SET NULL ON UPDATE NO ACTION)",
    "CREATE INDEX plain_d ON t(d)",
    "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, 1), (2, 2, 2, 2), (3, 3, 3, 3), (4, 4, 4, NULL)",
    "UPDATE OR REPLACE t SET d = 3",
    "SAVEPOINT s",
    "UPDATE OR REPLACE t SET b = 6",
  ])

  # On a tree of several pages an entry the UPDATE writes in place can sit on
  # an interior page, and the REPLACE delete before it can move entries. The
  # row grows, shrinks and keeps its size.
  describe "a table of several pages" do
    ReplaceRecheckFixture::TABLES.each do |table_kind, table|
      {"a trigger that writes another table" => "INSERT INTO log VALUES (old.id)",
       "a trigger that puts the key back"    => "INSERT INTO t VALUES (old.id + 1000, old.a, old.b)"}.each do |body_kind, body|
        ReplaceDifferential.check("UPDATE OR REPLACE over every tenth row of #{table_kind}, with #{body_kind}", [
          "PRAGMA recursive_triggers = ON",
          table,
          "CREATE TABLE log(x)",
          "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO t SELECT i, i, printf('%0400d', i) FROM n",
          "CREATE TRIGGER d AFTER DELETE ON t WHEN old.id < 1000 BEGIN #{body}; END",
        ] + (1..19).flat_map do |tenth|
          ["UPDATE OR REPLACE t SET a = #{tenth * 10 + 1}, b = printf('%0#{[400, 40, 900][tenth % 3]}d', #{tenth}) WHERE id = #{tenth * 10}",
           "INSERT OR REPLACE INTO t VALUES (#{tenth * 10 + 2}, #{tenth * 10 + 3}, #{tenth})"]
        end)
      end
    end
  end

  # The rowid's REPLACE waits for the indexes, and the recheck after it finds
  # the row's own key a.
  describe "an UPDATE that moves a row to a rowid ON CONFLICT REPLACE frees" do
    rows = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT REPLACE, b)",
      "INSERT INTO t VALUES (1, 1, 1), (4, 4, 4)",
    ]
    move = "UPDATE t SET id = 4 WHERE id = 1"
    {
      "a child row of the replaced row"        => ["CREATE TABLE c(x REFERENCES t(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (4)"],
      "a partial index and an empty child"     => ["CREATE TABLE c(x REFERENCES t(id))", "CREATE INDEX part ON t(b) WHERE b > 1"],
      "an expression index and an empty child" => ["CREATE TABLE c(x REFERENCES t(id))", "CREATE INDEX plus ON t(b + 1)"],
    }.each do |description, list_of_extras|
      ReplaceDifferential.check("is valid, with #{description}", rows + list_of_extras + [move])
      ReplaceRecheckFixture.fails_with("gives no error, with #{description}", nil, rows + list_of_extras + [move])
    end
    {
      "an empty child"                        => ["CREATE TABLE c(x REFERENCES t(id))"],
      "a child found by its own rowid"        => ["CREATE TABLE c(x INTEGER PRIMARY KEY REFERENCES t(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (4)"],
      "a cascade that gives a to another row" => ["CREATE TABLE c(x REFERENCES t(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (4)",
                                                  "CREATE TRIGGER d AFTER DELETE ON c BEGIN UPDATE t SET a = 50 WHERE id = 1; INSERT INTO t VALUES (9, 1, 0); END"],
    }.each do |description, list_of_extras|
      ReplaceDifferential.check("ends as in C, with #{description}", rows + list_of_extras + [move])
    end
  end

  # C checks no key that is not in the SET list after the triggers ran. The
  # engine refuses the duplicates that leaves (#382), but an UPDATE whose own
  # row is gone writes none, and passes as in C.
  ["", " WITHOUT ROWID"].each do |without_rowid|
    describe "an UPDATE whose row a REPLACE's cascade deletes#{without_rowid}" do
      setup = [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, b UNIQUE, p REFERENCES t(a) ON DELETE CASCADE)#{without_rowid}",
        "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
        "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO t VALUES (9, 90, 7, NULL); END",
        "INSERT INTO t VALUES (2, 2, 2, NULL), (1, 1, 1, 2), (3, 3, 3, NULL)",
        "INSERT INTO c VALUES (2)",
      ]
      ReplaceDifferential.check("skips the row, whose ABORT key a trigger took", setup + ["UPDATE t SET a = 2, b = 7 WHERE id = 1", "SELECT changes()"])
      ReplaceDifferential.check("goes on with the rows after it", setup + ["UPDATE t SET a = 2, b = b + 6 WHERE id IN (1, 3)", "SELECT changes()"])
      ReplaceDifferential.check("goes on to a later row that conflicts", setup + ["UPDATE t SET a = 2, b = 7", "SELECT changes()"])
      # The recheck comes before the skip: a REPLACE key a trigger took is
      # refused, as no key is the row's own any more.
      ReplaceDifferential.check("refuses the row, whose REPLACE key a trigger took",
        setup.map(&.sub("(9, 90, 7, NULL)", "(9, 2, 90, NULL)")) + ["UPDATE t SET a = 2, b = 7 WHERE id = 1"])
      ReplaceDifferential.check("skips it inside a transaction", setup + ["BEGIN", "UPDATE t SET a = 2, b = 7 WHERE id = 1", "SELECT changes()", "COMMIT"])
    end

    describe "a key the SET list leaves out#{without_rowid}" do
      setup = ->(body : String) do
        [
          "PRAGMA foreign_keys = ON",
          "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)#{without_rowid}",
          "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
          "CREATE TRIGGER d AFTER DELETE ON c BEGIN #{body}; END",
          "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)",
          "INSERT INTO c VALUES (2)",
          "UPDATE OR REPLACE t SET a = 2 WHERE id = 1",
        ]
      end
      taken = setup.call("UPDATE t SET b = 50 WHERE id = 1; INSERT INTO t VALUES (9, 90, 1)")
      ReplaceDifferential.check_named("is stored twice by C and refused by the engine when a trigger gives it to another row", :c_stored_a_duplicate, taken)
      if SQLiteEngineReferenceLibrary.linked?
        it "gives no error in C and UNIQUE from the engine" do
          ReplaceDifferential.last_errors(taken).should eq({nil, "UNIQUE constraint failed: t.b"})
        end
      end
      ReplaceDifferential.check_named("is written back when a trigger only changed it, where C damages its index", :c_damaged_an_index,
        setup.call("UPDATE t SET b = 50 WHERE id = 1"))
      ReplaceDifferential.check("passes when a trigger leaves the row's key alone", setup.call("INSERT INTO t VALUES (9, 90, 50)"))
    end
  end

  # With a key of two columns C's recheck takes row 9 for the row itself, and
  # skips the row only because it is gone.
  deleted = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(id, z, a UNIQUE ON CONFLICT REPLACE, p REFERENCES t(a) ON DELETE CASCADE, PRIMARY KEY(id, z)) WITHOUT ROWID",
    "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
    "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO t VALUES (9, 9, 2, NULL); END",
    "INSERT INTO t VALUES (2, 2, 2, NULL), (1, 1, 1, 2)",
    "INSERT INTO c VALUES (2)",
    "UPDATE t SET a = 2 WHERE id = 1",
  ]
  ReplaceDifferential.check_named("a deleted row's REPLACE key that a trigger took is refused where C skips the row", :c_skipped_a_row_it_should_refuse, deleted)
  if SQLiteEngineReferenceLibrary.linked?
    it "gives no error in C and the engine's own for that deleted row" do
      ReplaceDifferential.last_errors(deleted).should eq({nil, "UNIQUE constraint failed: t.a"})
    end
  end

  # The trigger moves the first row to another key and takes the key b = 7. C
  # finds the row gone from its old key and skips it (#382); the second row was
  # replaced.
  moved = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(id INTEGER, a UNIQUE, b UNIQUE, PRIMARY KEY(id, a)) WITHOUT ROWID",
    "CREATE TABLE c(x REFERENCES t(b) ON DELETE SET NULL)",
    "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
    "INSERT INTO c VALUES (2)",
    "CREATE TRIGGER r AFTER UPDATE ON c BEGIN UPDATE t SET a = 55 WHERE id = 1; INSERT INTO t VALUES (21, 86, 7); END",
    "UPDATE OR REPLACE t SET a = 2, b = 7 WHERE id IN (1, 2)",
  ]
  ReplaceDifferential.check_named("a key taken while a trigger moves the row is refused where C skips the row", :c_skipped_a_row_it_should_refuse, moved)

  # Two rows share id = 2: only the whole key names the one C skips.
  shared = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(id INTEGER, a UNIQUE ON CONFLICT REPLACE, b UNIQUE, d REFERENCES t(a) ON DELETE CASCADE, PRIMARY KEY(id, b)) WITHOUT ROWID",
    "INSERT INTO t VALUES (2, 4, 4, NULL), (3, 3, 3, NULL), (2, 2, 2, 3)",
    "CREATE TRIGGER r AFTER DELETE ON t WHEN old.id = 2 BEGIN INSERT INTO t VALUES (24, 80, 2, NULL); END",
    "UPDATE t SET a = 3 WHERE id IN (2, 3)",
  ]
  ReplaceDifferential.check_named("a key taken while a cascade deletes one of two rows with its id is refused where C skips the row", :c_skipped_a_row_it_should_refuse, shared)

  # C computes each index's WHERE and key among the checks, in their order, so
  # a failing expression can come before or after a REPLACE's delete. Its
  # statement journal brings a deleted row back.
  describe "an expression that fails for the new row" do
    failing = "json_extract(b, '$')"
    list_of_statements = [
      "INSERT OR REPLACE INTO t(id, a, k, b) VALUES (9, 1, 99, '{bad')",
      "INSERT OR REPLACE INTO t(id, a, k, b) VALUES (1, 1, 99, '{bad')",
      "INSERT OR REPLACE INTO t(id, a, k, b) VALUES (9, 1, 22, '{bad')",
      "UPDATE OR REPLACE t SET a = 1, b = '{bad' WHERE id = 3",
      "UPDATE OR REPLACE t SET id = 1, b = '{bad' WHERE id = 3",
      "UPDATE OR REPLACE t SET a = 1, k = 22, b = '{bad' WHERE id = 3",
      "INSERT INTO t(id, a, k, b) VALUES (9, 1, 99, '{bad')",
      "UPDATE t SET a = 1, b = '{bad' WHERE id = 3",
    ]
    {
      "a plain index"                           => {"a UNIQUE, k, b", ["CREATE INDEX je ON t(#{failing})"]},
      "a plain index beside a REPLACE column"   => {"a UNIQUE ON CONFLICT REPLACE, k, b", ["CREATE INDEX je ON t(#{failing})"]},
      "a unique index checked first"            => {"a, k, b", ["CREATE UNIQUE INDEX ia ON t(a)", "CREATE UNIQUE INDEX je ON t(#{failing})"]},
      "a unique index checked second"           => {"a, k, b", ["CREATE UNIQUE INDEX je ON t(#{failing})", "CREATE UNIQUE INDEX ia ON t(a)"]},
      "a plain index between two unique ones"   => {"a, k, b", ["CREATE UNIQUE INDEX ia ON t(a)", "CREATE INDEX je ON t(#{failing})", "CREATE UNIQUE INDEX ik ON t(k)"]},
      "a partial index's WHERE, checked first"  => {"a, k, b", ["CREATE UNIQUE INDEX ia ON t(a)", "CREATE UNIQUE INDEX je ON t(k) WHERE #{failing} > 0"]},
      "a partial index's WHERE, checked second" => {"a, k, b", ["CREATE UNIQUE INDEX je ON t(k) WHERE #{failing} > 0", "CREATE UNIQUE INDEX ia ON t(a)"]},
      "a plain partial index's WHERE"           => {"a UNIQUE, k, b", ["CREATE INDEX je ON t(k) WHERE #{failing} > 0"]},
      "a CHECK"                                 => {"a UNIQUE, k, b, CHECK (#{failing} IS NOT 9)", [] of String},
      "a STORED column"                         => {"a UNIQUE, k, b, g AS (#{failing}) STORED", [] of String},
      "a VIRTUAL column with an index"          => {"a UNIQUE, k, b, g AS (#{failing}) VIRTUAL", ["CREATE INDEX ig ON t(g)"]},
    }.each do |description, (columns, list_of_indexes)|
      ["", " WITHOUT ROWID"].each do |without_rowid|
        list_of_statements.each do |statement|
          ReplaceDifferential.check("in #{description}#{without_rowid} keeps the rows: #{statement}", [
            "CREATE TABLE t(id INTEGER PRIMARY KEY, #{columns})#{without_rowid}",
          ] + list_of_indexes + [
            "INSERT INTO t(id, a, k, b) VALUES (1, 1, 11, '1'), (2, 2, 22, '2'), (3, 3, 33, '3')",
            "BEGIN", statement, "SELECT id, a, k, b FROM t ORDER BY id", "COMMIT",
          ])
        end
      end
    end
    # The statement journal undoes the rows before the failing one too (#351).
    ["", " WITHOUT ROWID"].each do |without_rowid|
      {
        "INSERT OR REPLACE INTO t(id, a, b) VALUES (4, 1, '7'), (5, 2, '{bad')",
        "INSERT OR REPLACE INTO t(id, a, b) SELECT id + 5, a, CASE id WHEN 3 THEN '{bad' ELSE '7' END FROM t",
        "INSERT INTO t(id, a, b) VALUES (4, 4, '7'), (5, 5, '{bad')",
        "INSERT OR IGNORE INTO t(id, a, b) VALUES (4, 4, '7'), (5, 5, '{bad')",
        "UPDATE OR REPLACE t SET a = a + 1, b = CASE id WHEN 3 THEN '{bad' ELSE '7' END WHERE id IN (1, 3)",
        "UPDATE OR REPLACE t SET b = CASE id WHEN 3 THEN '{bad' ELSE '7' END WHERE id IN (1, 2, 3)",
        "UPDATE OR IGNORE t SET b = CASE id WHEN 3 THEN '{bad' ELSE '7' END WHERE id IN (1, 2, 3)",
      }.each do |statement|
        {"an index"        => "CREATE INDEX je ON t(#{failing})",
         "a partial index" => "CREATE INDEX je ON t(a) WHERE #{failing} > 0"}.each do |description, index|
          ReplaceDifferential.check("in #{description}#{without_rowid} undoes the rows before it: #{statement}", [
            "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b)#{without_rowid}", index,
            "INSERT INTO t VALUES (1, 1, '1'), (2, 2, '2'), (3, 3, '3')",
            "BEGIN", statement, "SELECT * FROM t", "COMMIT",
          ])
        end
      end
    end
    ReplaceDifferential.check("keeps the committed row of an INSERT OR REPLACE without a rowid", [
      "CREATE TABLE t(a UNIQUE, b)", "CREATE INDEX je ON t(b->'$')", "INSERT INTO t VALUES (1, '1')",
      "BEGIN", "INSERT OR REPLACE INTO t VALUES (1, '{bad')", "COMMIT",
    ])
    ReplaceDifferential.check("leaves an index the UPDATE does not write alone", [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b)",
      "INSERT INTO t VALUES (1, 1, '1'), (2, 2, '2')",
      "CREATE INDEX je ON t(b->'$')",
      "BEGIN", "UPDATE OR REPLACE t SET a = 1 WHERE id = 2", "COMMIT",
    ])
  end

  # The rows the statement keeps when the replaced row's trigger fails follow
  # from its statement journal (#351), whose rule counts this recheck's ABORT.
  describe "a function that fails in the replaced row's DELETE trigger, in a transaction" do
    ["", " WITHOUT ROWID"].each do |without_rowid|
      {"INSERT OR REPLACE INTO t VALUES (1, 9)", "INSERT OR REPLACE INTO t VALUES (9, 1)", "UPDATE OR REPLACE t SET a = 1 WHERE id = 2", "UPDATE OR REPLACE t SET id = 1 WHERE id = 2"}.each do |statement|
        ReplaceDifferential.check("keeps the row#{without_rowid}: #{statement}", [
          "PRAGMA recursive_triggers = ON",
          "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)#{without_rowid}",
          "CREATE TRIGGER d AFTER DELETE ON t BEGIN SELECT abs(-9223372036854775808); END",
          "INSERT INTO t VALUES (1, 1), (2, 2)",
          "BEGIN", statement, "SELECT * FROM t", "COMMIT",
        ])
      end
    end
  end

  # The trigger's own write fails, after the REPLACE's delete.
  describe "a write by the replaced row's DELETE trigger that fails, in a transaction" do
    failing = "json_extract(v, '$')"
    ["", " WITHOUT ROWID"].each do |without_rowid|
      {
        "an index"              => {"v", "CREATE INDEX iv ON u(#{failing})"},
        "a partial index"       => {"v", "CREATE INDEX iv ON u(k) WHERE #{failing} > 0"},
        "a CHECK"               => {"v CHECK (#{failing} IS NOT 9)", nil},
        "a STORED column"       => {"v, g AS (#{failing}) STORED", nil},
        "an indexed generation" => {"v, g AS (#{failing}) VIRTUAL", "CREATE INDEX iv ON u(g)"},
      }.each do |description, (columns, index)|
        {"INSERT INTO u(k, v) VALUES (9, '{bad')", "UPDATE u SET v = '{bad' WHERE k = 1", "DELETE FROM u WHERE k = json_extract('{bad', '$')"}.each do |write|
          {"INSERT OR REPLACE INTO t VALUES (9, 1)", "UPDATE OR REPLACE t SET a = 1 WHERE id = 2"}.each do |statement|
            ReplaceDifferential.check("in #{description}#{without_rowid} keeps the rows: #{write}; #{statement}", [
              "PRAGMA recursive_triggers = ON",
              "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)#{without_rowid}",
              "CREATE TABLE u(k INTEGER PRIMARY KEY, #{columns})#{without_rowid}", index,
              "INSERT INTO t VALUES (1, 1), (2, 2)", "INSERT INTO u(k, v) VALUES (1, '1'), (2, '2')",
              "CREATE TRIGGER d AFTER DELETE ON t BEGIN #{write}; END",
              "BEGIN", statement, "SELECT * FROM t", "SELECT k, v FROM u", "COMMIT",
            ].compact)
          end
        end
      end
    end
  end

  # C's pinned cursor refuses a write only while it stands on a row, and the
  # delete of the last row leaves it on none.
  describe "a write by the DELETE trigger of the row UPDATE OR REPLACE found by an index" do
    ["", " WITHOUT ROWID"].each do |without_rowid|
      emptied = [
        "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, p REFERENCES t(id) ON DELETE CASCADE)#{without_rowid}",
        "CREATE TABLE log(x)",
        "CREATE TRIGGER d AFTER DELETE ON t WHEN old.id = 3 BEGIN INSERT INTO t VALUES (8, 8, NULL); INSERT INTO t VALUES (9, 9, NULL); INSERT INTO log SELECT count(*) FROM t; END",
      ]
      update = "UPDATE OR REPLACE t SET id = 2, a = 3 WHERE id = 1"
      ReplaceDifferential.check("is allowed when the delete emptied the table#{without_rowid}",
        emptied + ["INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2), (3, 3, NULL)", update, "SELECT x FROM log"])
      ReplaceDifferential.check("is refused when the delete left one row#{without_rowid}",
        emptied + ["INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2), (3, 3, NULL), (4, 4, NULL)", update])
      ReplaceDifferential.check("is refused before the delete of the last row#{without_rowid}",
        emptied.map(&.sub("AFTER", "BEFORE")) + ["INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2), (3, 3, NULL)", update])
    end
  end

  # #383: sqlite3GenerateRowDelete reads the old row before its BEFORE DELETE
  # triggers, and its foreign key checks and actions use those values.
  describe "a BEFORE DELETE trigger that rewrites the row" do
    ["", " DEFERRABLE INITIALLY DEFERRED"].each do |deferrable|
      {"DELETE FROM c WHERE id = 1", "INSERT OR REPLACE INTO c VALUES (1, 1, 'new')"}.each do |statement|
        {"5" => "a missing parent", "2" => "another parent", "NULL" => "NULL"}.each do |value, new_parent|
          description = "of the child to #{new_parent}: #{statement}#{deferrable}"
          list_of_statements = [
            "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON",
            "CREATE TABLE p(id INTEGER PRIMARY KEY)",
            "CREATE TABLE c(id INTEGER PRIMARY KEY, w REFERENCES p(id)#{deferrable}, v)",
            "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1, 1, 'old')",
            "CREATE TRIGGER r BEFORE DELETE ON c BEGIN UPDATE c SET w = #{value} WHERE id = old.id; END",
            statement,
          ]
          # C counts the reference the trigger wrote as an orphan and, once the
          # row is gone, still does (#382).
          next ReplaceDifferential.check_named(description, ReplaceDifferential::Named::CRefusedAValidKey, list_of_statements) if value == "5"
          ReplaceDifferential.check(description, list_of_statements)
        end
      end
      {"DELETE FROM p WHERE id = 1", "INSERT OR REPLACE INTO p VALUES (1, 1)"}.each do |statement|
        ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"].each do |action|
          description = "of the parent, ON DELETE #{action}: #{statement}#{deferrable}"
          list_of_statements = [
            "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON",
            "CREATE TABLE p(id INTEGER PRIMARY KEY, k UNIQUE)",
            "CREATE TABLE c(w REFERENCES p(k) ON DELETE #{action}#{deferrable})",
            "INSERT INTO p VALUES (1, 1)", "INSERT INTO c VALUES (1)",
            "CREATE TRIGGER r BEFORE DELETE ON p BEGIN UPDATE p SET k = 7 WHERE id = old.id; END",
            statement,
          ]
          # C's action looks for children of the key the row had before the
          # trigger, 1; the engine's for those of the key it has now, 7 (#422).
          # So C changes a child more in a DELETE both refuse, and refuses a
          # REPLACE that brings the child's parent back (#382).
          acts = action.in?("CASCADE", "SET NULL")
          if acts && statement.starts_with?("INSERT") && SQLiteEngineReferenceLibrary.linked?
            it "#{description} is accepted, C refuses it" do
              ReplaceDifferential.last_errors(list_of_statements).should eq({"FOREIGN KEY constraint failed", nil})
            end
          elsif statement.starts_with?("INSERT")
            ReplaceDifferential.check_named(description, ReplaceDifferential::Named::CRefusedAValidKey, list_of_statements)
          else
            ReplaceDifferential.check(description, list_of_statements, compares_total_changes: !acts)
          end
        end
      end
    end
  end

  # C writes the old key of the row back without its index entry (#382, 2 B),
  # and then misses it as the parent of c.
  describe "a child whose parent key a trigger changed and the UPDATE writes back" do
    list_of_statements = [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "CREATE TRIGGER d AFTER DELETE ON c BEGIN UPDATE t SET b = 56 WHERE id = 3; END",
      "INSERT INTO t VALUES (3, 3, 3), (4, 4, 4)",
      "INSERT INTO c VALUES (3), (4)",
      "UPDATE OR REPLACE t SET a = 4 WHERE id = 3",
    ]
    ReplaceDifferential.check_named("keeps its parent, and C refuses the statement", :c_refused_a_valid_key, list_of_statements)
    ReplaceDifferential.check("has none when the UPDATE writes another key", list_of_statements.map(&.sub("SET a = 4 WHERE", "SET a = 4, b = 9 WHERE")))
  end

  # The row lost its parent to a REPLACE before (#382, 8.10); C stored it.
  describe "an old row that keeps its missing key while its own key changes" do
    setup = [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)",
      "INSERT INTO t VALUES (1, 1, 1, NULL), (2, 3, 4, 4)",
      "PRAGMA foreign_keys = ON",
    ]
    ReplaceDifferential.check_named("is updated, and refused by C", :c_refused_a_valid_key, setup + ["UPDATE OR REPLACE t SET a = 1, b = 7 WHERE id = 2"])
    ReplaceDifferential.check("is refused when it gets another missing key", setup + ["UPDATE OR REPLACE t SET a = 1, d = 8 WHERE id = 2"])
  end

  # The trigger moves row 2's key 2 to 51 before the REPLACE's cascade deletes
  # the row. C's action takes the child of 2, whose trigger adds row 20 a second
  # time; the engine's takes none, and the child of 2 is left without a parent.
  describe "a cascade that runs for a key a trigger moved" do
    ReplaceDifferential.check_named("is refused by both, for different errors", :c_refused_in_an_action_for_the_old_key, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(a) ON DELETE CASCADE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (1, 1, 1, NULL), (4, 4, 4, NULL), (2, 2, 2, 4)",
      "INSERT INTO c VALUES (1), (2), (4)",
      "CREATE TRIGGER r BEFORE DELETE ON t BEGIN UPDATE t SET b = 51 WHERE id = 2; END",
      "CREATE TRIGGER s AFTER DELETE ON c BEGIN INSERT INTO t VALUES (20, 84, 7, NULL); END",
      "UPDATE OR REPLACE t SET b = 4 WHERE id = 1",
    ])

    # C's action deletes both children of row 2's old key, and the second one's
    # trigger adds row 21 again; the engine's deletes none, and meets b = 2 once
    # row 3 is replaced.
    ReplaceDifferential.check_named("is refused by both, for two UNIQUE keys", :c_refused_in_an_action_for_the_old_key, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (2, 2, 2), (3, 3, 3)",
      "INSERT INTO c VALUES (2), (2), (3)",
      "PRAGMA recursive_triggers = ON",
      "CREATE TRIGGER r BEFORE DELETE ON t WHEN old.id = 2 BEGIN UPDATE t SET b = 50 WHERE id = 2; END",
      "CREATE TRIGGER s AFTER DELETE ON c BEGIN INSERT INTO t VALUES (21, 87, 2); END",
      "INSERT OR REPLACE INTO t VALUES (2, 3, 2)",
    ])

    # C's action deletes the child of row 3's old key, and its trigger moves the
    # key of row 1 away from child 1. The engine's action finds no child of row 3,
    # whose child gets its parent back; the delete of row 1 takes child 1 along.
    ReplaceDifferential.check_named("is refused by C alone, whose action leaves an orphan", :c_refused_in_an_action_for_the_old_key, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (1, 1, 1), (3, 3, 3)",
      "INSERT INTO c VALUES (1), (3)",
      "PRAGMA recursive_triggers = ON",
      "CREATE TRIGGER r BEFORE DELETE ON t WHEN old.id = 3 BEGIN SELECT 1; UPDATE t SET b = 50 WHERE id = 3; END",
      "CREATE TRIGGER s AFTER DELETE ON c WHEN old.x = 3 BEGIN UPDATE t SET b = 53 WHERE id = 1; END",
      "INSERT OR REPLACE INTO t VALUES (3, 1, 3)",
    ])

    # C's action deletes the child of row 3's old key, and its trigger meets
    # a = 4. The engine's finds no child, and goes on to the key of the index.
    ReplaceDifferential.check_named("is refused by both, for a UNIQUE key and for a failing expression", :c_refused_in_an_action_for_the_old_key, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, e)",
      "CREATE INDEX plain_e ON t(json_extract(e, '$'))",
      "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (3, 3, '1'), (4, 4, '1')",
      "INSERT INTO c VALUES (3)",
      "PRAGMA recursive_triggers = ON",
      "CREATE TRIGGER r BEFORE DELETE ON t BEGIN SELECT 1; UPDATE t SET a = 53 WHERE id = 3; END",
      "CREATE TRIGGER s AFTER DELETE ON c BEGIN INSERT INTO t VALUES (25, 4, '1'); END",
      "INSERT OR REPLACE INTO t VALUES (3, 5, '{bad')",
    ])

    # Row 1 is a child of the row 3 it replaces. C's action for a = 3 deletes row
    # 1 in the middle of its own UPDATE. The UPDATE of row 1 alone shows it, and
    # no row is left without its parent there.
    ReplaceDifferential.check_named("is refused by C alone, whose action deletes the row that the UPDATE moves", :c_refused_a_valid_key, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (3, 3, NULL), (1, 1, 3), (2, 2, NULL)",
      "PRAGMA recursive_triggers = ON",
      "CREATE TRIGGER r BEFORE DELETE ON t WHEN old.a = 3 BEGIN SELECT 1; UPDATE t SET a = 56 WHERE id = 3; END",
      "UPDATE OR REPLACE t SET id = 3 WHERE id IN (1, 2)",
    ])

    # C stops at the second row 27 with FAIL, which reports the foreign key, and
    # the engine at the end of the statement: last_insert_rowid() is 2 and 1.
    list_of_statements = [
      "PRAGMA foreign_keys = ON",
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT FAIL, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (1, 1, 1), (4, 4, 4)",
      "INSERT INTO c VALUES (1), (4)",
      "CREATE TRIGGER r BEFORE DELETE ON t WHEN old.id = 1 BEGIN UPDATE t SET b = 51 WHERE id = 1; END",
      "CREATE TRIGGER s AFTER DELETE ON c BEGIN INSERT INTO t VALUES (27, 27, 27); END",
      "INSERT OR REPLACE INTO t VALUES (1, 4, 5)",
    ]
    ReplaceDifferential.check_named("is refused by both with one error, C before it stores the row", :c_refused_in_an_action_for_the_old_key, list_of_statements)
    ReplaceDifferential.check("is refused alike when no trigger moves the key", list_of_statements.reject(&.includes?("TRIGGER r")),
      compares_total_changes: false) # C stops inside a foreign key action (#376)
  end

  describe "RAISE(IGNORE) in the replaced row's trigger" do
    ["BEFORE", "AFTER"].each do |time|
      ReplaceDifferential.check("ends a #{time} delete and leaves the checks to go on", [
        "PRAGMA recursive_triggers = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE)",
        "CREATE TRIGGER d #{time} DELETE ON t BEGIN SELECT RAISE(IGNORE); END",
        "INSERT INTO t VALUES (1, 1), (2, 2)",
        "INSERT OR REPLACE INTO t VALUES (3, 2)",
        "INSERT OR REPLACE INTO t VALUES (1, 9)",
        "UPDATE OR REPLACE t SET a = 9 WHERE id = 3",
      ])
    end

    # The two scripts of #375's comments and their variants; several children
    # and child tables are in raise_ignore_in_action_differential_spec.cr.
    ["", " WITHOUT ROWID"].each do |without_rowid|
      ["BEFORE", "AFTER"].each do |time|
        {"INSERT OR REPLACE INTO t VALUES (3, 'new')", "UPDATE OR REPLACE t SET id = 3, v = 'new' WHERE id = 5"}.each do |statement|
          ["ON", "OFF"].each do |recursive|
            ReplaceDifferential.check("#{time} DELETE of the row, recursive_triggers #{recursive}#{without_rowid}: #{statement}", [
              "PRAGMA recursive_triggers = #{recursive}",
              "CREATE TABLE t(id INTEGER PRIMARY KEY, v)#{without_rowid}",
              "CREATE TRIGGER r #{time} DELETE ON t BEGIN SELECT RAISE(IGNORE); END",
              "INSERT INTO t VALUES (3, 'old'), (5, 'five')",
              statement,
            ])
          end
          ["CASCADE", "SET NULL"].each do |action|
            ReplaceDifferential.check("#{time} trigger of the only child, #{action}#{without_rowid}: #{statement}", [
              "PRAGMA foreign_keys = ON",
              "CREATE TABLE t(id INTEGER PRIMARY KEY, v)#{without_rowid}",
              "CREATE TABLE c(id INTEGER PRIMARY KEY, w REFERENCES t(id) ON DELETE #{action})",
              "CREATE TRIGGER r #{time} #{action == "CASCADE" ? "DELETE" : "UPDATE"} ON c BEGIN SELECT RAISE(IGNORE); END",
              "INSERT INTO t VALUES (3, 'old'), (5, 'five')", "INSERT INTO c VALUES (1, 3)",
              statement,
            ])
          end
        end
      end
    end
  end
end
