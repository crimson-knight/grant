require "spec"
require "../../../support/sqlite_engine/replace_differential"

# REPLACE against C SQLite 3.51.0 (#352): the order of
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
end

describe "REPLACE rechecks its keys as C SQLite 3.51.0 does (#352)" do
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
    ReplaceDifferential.check_named("an ABORT index is not checked again, so C stores the trigger's duplicate and the engine refuses it", :c_stored_a_duplicate, [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE ON CONFLICT REPLACE)",
      "CREATE TRIGGER d AFTER DELETE ON t BEGIN INSERT INTO t VALUES (50, 7, 99); END",
      "INSERT INTO t VALUES (1, 1, 1)",
      "INSERT INTO t VALUES (2, 7, 1)",
    ])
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
    # The rule (#382): an UPDATE's own key always passes, and any other row's
    # key is always refused. C's copied check leaves out OP_IdxRowid, so it
    # compares what its register holds: the rowid the first checks read last,
    # or what the replaced row's delete left there.
    ReplaceDifferential.check_named("passes when the first checks read another row last, where C refuses it", :c_refused_a_valid_update, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE)",
      "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
      "UPDATE OR REPLACE t SET a = 2, b = 1 WHERE id = 1",
      "UPDATE OR REPLACE t SET a = 1, b = 2 WHERE id = 1",
    ])
    ReplaceDifferential.check_named("hides a duplicate from C when the first checks read it last, and the engine refuses it", :c_stored_a_duplicate, [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)",
      "CREATE TABLE c(x REFERENCES t(b) ON DELETE CASCADE)",
      "CREATE TRIGGER d AFTER DELETE ON c BEGIN INSERT INTO t VALUES (9, 77, 2); END",
      "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)",
      "INSERT INTO c VALUES (2)",
      "UPDATE OR REPLACE t SET a = 1, b = 2 WHERE id = 1",
    ])
    own_row = [
      "PRAGMA recursive_triggers = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, x)",
      "CREATE INDEX ex ON t(abs(x))",
      "CREATE UNIQUE INDEX ub ON t(b)",
      "CREATE TRIGGER r AFTER DELETE ON t BEGIN SELECT 1; END",
    ]
    ReplaceDifferential.check("passes in both when an index expression changed C's register", own_row + [
      "DROP INDEX ub",
      "CREATE UNIQUE INDEX ua ON t(a)",
      "CREATE UNIQUE INDEX ub ON t(b)",
      "INSERT INTO t VALUES (1, 1, 1, 1), (4, 4, 4, 4)",
      "UPDATE OR REPLACE t SET a = 4, b = 1, x = 1 WHERE id = 1",
    ])
    moved = own_row + ["INSERT INTO t VALUES (1, 1, 1, 7), (4, 4, 4, 4)", "UPDATE OR REPLACE t SET id = 4 WHERE id = 1"]
    ReplaceDifferential.check_named("passes when the rowid's REPLACE did not wait, where C refuses it", :c_refused_a_valid_update, moved)
    if SQLiteEngineReferenceLibrary.linked?
      it "gives C's error and none from the engine when the rowid's REPLACE did not wait" do
        ReplaceDifferential.last_errors(moved).should eq({"UNIQUE constraint failed: t.b", nil})
      end
    end
    # The engine runs a statement C does not, which stands for a fault: it replaces
    # where C's first check refuses. The name asks for a recheck in C, so for a
    # delete that can run something, and for a key that REPLACEs.
    if SQLiteEngineReferenceLibrary.linked?
      {
        {"UPDATE OR REPLACE t SET b = 2 WHERE id = 1", "ON"}  => ReplaceDifferential::Named::CRefusedAValidUpdate,
        {"UPDATE OR REPLACE t SET b = 2 WHERE id = 1", "OFF"} => nil,
        {"UPDATE t SET b = 2 WHERE id = 1", "ON"}             => nil,
        {"UPDATE t SET b = 2 WHERE id = 1", "OFF"}            => nil,
      }.each do |(sql, foreign_keys), named|
        it "#{named ? "gives" : "gives no"} name to a key C refuses in #{sql}, foreign_keys #{foreign_keys}" do
          ReplaceDifferential.with_pair do |pair|
            ["PRAGMA foreign_keys = #{foreign_keys}", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)", "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)"].each do |setup|
              {pair.c_step(setup), pair.engine_step(setup)}.each(&.outcome.error.should be_nil)
            end
            refused = pair.c_step("UPDATE t SET b = 2 WHERE id = 1").outcome.error
            refused.should eq("UNIQUE constraint failed: t.b")
            pair.engine_step("UPDATE OR REPLACE t SET b = 2 WHERE id = 1").outcome.error.should be_nil
            ReplaceDifferential.named_difference(pair, sql, refused, nil, false, [] of String, [] of String).should eq(named)
          end
        end
      end
    end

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
    # The cascade sets p to NULL, the UPDATE writes back the p it read, and
    # update.c leaves plain_p out of the indexes it moves.
    if SQLiteEngineReferenceLibrary.linked?
      it "stays right for the row a cascade changed, where C damages its own" do
        result = ReplaceDifferential.run([
          "PRAGMA foreign_keys = ON",
          "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, p REFERENCES t(a) ON DELETE SET NULL)",
          "CREATE INDEX plain_p ON t(p)",
          "INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)",
          "UPDATE OR REPLACE t SET a = 2 WHERE id = 1",
        ])
        result.difference.should be_nil
        result.list_of_named.should eq([ReplaceDifferential::Named::CDamagedAnIndex])
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("the index C damages")
    end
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

  # #382: the rowid's REPLACE waits for the indexes and its row delete reuses
  # the register C's recheck reads, so C refuses the row's own key a.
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
      ReplaceDifferential.check_named("is valid and C refuses it, with #{description}", :c_refused_a_valid_update, rows + list_of_extras + [move])
      if SQLiteEngineReferenceLibrary.linked?
        it "gives C's error and none from the engine, with #{description}" do
          ReplaceDifferential.last_errors(rows + list_of_extras + [move]).should eq({"UNIQUE constraint failed: t.a", nil})
        end
      end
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

  # C has no check of a key that is not REPLACE, or not in the SET list, after
  # the triggers ran. The engine refuses the duplicates that leaves (#382),
  # but an UPDATE whose own row is gone writes none, and passes as in C.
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

  # #383: sqlite3GenerateRowDelete reads the old row before its BEFORE DELETE
  # triggers, and its foreign key checks and actions use those values.
  # C computes each index's WHERE and key among the checks, in their order, so
  # a failing expression can come before or after a REPLACE's delete.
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
    # The schemas, with the statements C loses a committed row in: those of a
    # rowid table and of a WITHOUT ROWID one.
    {
      "a plain index"                           => {["a UNIQUE, k, b"], ["CREATE INDEX je ON t(#{failing})"], [] of Int32, [] of Int32},
      "a plain index beside a REPLACE column"   => {["a UNIQUE ON CONFLICT REPLACE, k, b"], ["CREATE INDEX je ON t(#{failing})"], [] of Int32, [] of Int32},
      "a unique index checked first"            => {["a, k, b"], ["CREATE UNIQUE INDEX ia ON t(a)", "CREATE UNIQUE INDEX je ON t(#{failing})"], [] of Int32, [] of Int32},
      "a unique index checked second"           => {["a, k, b"], ["CREATE UNIQUE INDEX je ON t(#{failing})", "CREATE UNIQUE INDEX ia ON t(a)"], [3, 5], [0, 1, 2, 3, 5]},
      "a plain index between two unique ones"   => {["a, k, b"], ["CREATE UNIQUE INDEX ia ON t(a)", "CREATE INDEX je ON t(#{failing})", "CREATE UNIQUE INDEX ik ON t(k)"], [5], [2, 5]},
      "a partial index's WHERE, checked first"  => {["a, k, b"], ["CREATE UNIQUE INDEX ia ON t(a)", "CREATE UNIQUE INDEX je ON t(k) WHERE #{failing} > 0"], [] of Int32, [] of Int32},
      "a partial index's WHERE, checked second" => {["a, k, b"], ["CREATE UNIQUE INDEX je ON t(k) WHERE #{failing} > 0", "CREATE UNIQUE INDEX ia ON t(a)"], [3, 5], [0, 1, 2, 3, 5]},
      "a plain partial index's WHERE"           => {["a UNIQUE, k, b"], ["CREATE INDEX je ON t(k) WHERE #{failing} > 0"], [] of Int32, [] of Int32},
      "a CHECK"                                 => {["a UNIQUE, k, b, CHECK (#{failing} IS NOT 9)"], [] of String, [] of Int32, [] of Int32},
      "a STORED column"                         => {["a UNIQUE, k, b, g AS (#{failing}) STORED"], [] of String, [] of Int32, [] of Int32},
      "a VIRTUAL column with an index"          => {["a UNIQUE, k, b, g AS (#{failing}) VIRTUAL"], ["CREATE INDEX ig ON t(g)"], [] of Int32, [] of Int32},
    }.each do |description, (columns, list_of_indexes, lost_by_rowid, lost_without_rowid)|
      {"" => lost_by_rowid, " WITHOUT ROWID" => lost_without_rowid}.each do |without_rowid, list_of_lost|
        list_of_statements.each_with_index do |statement, position|
          script = ["CREATE TABLE t(id INTEGER PRIMARY KEY, #{columns.first})#{without_rowid}"] + list_of_indexes + [
            "INSERT INTO t(id, a, k, b) VALUES (1, 1, 11, '1'), (2, 2, 22, '2'), (3, 3, 33, '3')",
            "BEGIN", statement, "COMMIT",
          ]
          if list_of_lost.includes?(position)
            ReplaceDifferential.check_named("in #{description}#{without_rowid} keeps the rows, where C loses one: #{statement}", :c_lost_a_replaced_row, script)
          else
            ReplaceDifferential.check("in #{description}#{without_rowid} ends as in C: #{statement}", script)
          end
        end
      end
    end
    # With several rows C has a statement journal, for the functions of the
    # index expressions too, and undoes the rows before the failing one (#351).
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

  describe "a BEFORE DELETE trigger that rewrites the row" do
    ["", " DEFERRABLE INITIALLY DEFERRED"].each do |deferrable|
      {"DELETE FROM c WHERE id = 1", "INSERT OR REPLACE INTO c VALUES (1, 1, 'new')"}.each do |statement|
        {"5" => "a missing parent", "2" => "another parent", "NULL" => "NULL"}.each do |value, description|
          ReplaceDifferential.check("of the child to #{description}: #{statement}#{deferrable}", [
            "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON",
            "CREATE TABLE p(id INTEGER PRIMARY KEY)",
            "CREATE TABLE c(id INTEGER PRIMARY KEY, w REFERENCES p(id)#{deferrable}, v)",
            "INSERT INTO p VALUES (1), (2)", "INSERT INTO c VALUES (1, 1, 'old')",
            "CREATE TRIGGER r BEFORE DELETE ON c BEGIN UPDATE c SET w = #{value} WHERE id = old.id; END",
            statement,
          ])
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
          else
            ReplaceDifferential.check(description, list_of_statements, compares_total_changes: !acts)
          end
        end
      end
    end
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
