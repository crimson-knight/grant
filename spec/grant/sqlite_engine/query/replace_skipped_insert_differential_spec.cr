require "spec"
require "../../../support/sqlite_engine/replace_differential"

# An INSERT that another key skips or fails after a REPLACE could delete a row
# (#352, #382). Every REPLACE comes last, with ON CONFLICT clauses or without
# (ipkTop), so the key that stops the row is looked at before anything is
# deleted, and no row is lost.
#
# None of SQLite's own test cases has ON CONFLICT clauses on a table whose keys
# declare different actions: this file is the only spec that guards the shape,
# beside the random `ReplaceWorkload.upserts`.
module ReplaceSkippedInsertFixture
  # What the delete of a row runs: nothing, a trigger, a cascade.
  FIRES = {
    "no trigger"       => [] of String,
    "a DELETE trigger" => ["PRAGMA recursive_triggers = ON", "CREATE TRIGGER r AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END"],
    "a cascade"        => ["PRAGMA foreign_keys = ON", "CREATE TABLE c(x REFERENCES t(id) ON DELETE CASCADE)", "INSERT INTO c VALUES (1), (2)"],
  }

  WRAPPERS = {"outside a transaction" => nil, "in a transaction" => "BEGIN"}

  ROWS = "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3)"

  def self.table(id : String, a : String, b : String, without_rowid : String = "") : Array(String)
    ["CREATE TABLE log(x)", "CREATE TABLE t(id INTEGER PRIMARY KEY#{id}, a UNIQUE#{a}, b UNIQUE#{b})#{without_rowid}"]
  end

  # The engine alone: the error of the last statement, changes() after it, the
  # rows of t, c, e and log, where they exist, and what C's integrity_check says of the file.
  def self.engine_result(list_of_statements : Array(String)) : {String?, Int64, Array(String), String}
    ReplaceDifferential.with_pair do |pair|
      last = list_of_statements.map { |sql| ReplaceDifferential.engine_step(pair, sql).first }.last
      ReplaceDifferential.engine_step(pair, "COMMIT") if pair.session.in_transaction?
      connection = SQLiteQueryOracle::Connection.new(pair.engine_path)
      begin
        list_of_tables = connection.query("SELECT name FROM sqlite_schema WHERE type = 'table'").list_of_rows.map(&.first.to_s)
        rows = (["t", "c", "e", "log"] & list_of_tables).flat_map { |name| connection.query("SELECT * FROM #{name}").list_of_rows.map { |row| "#{name} #{row.join("|")}" } }
        {last.outcome.error, last.changes, rows, connection.query("PRAGMA integrity_check").list_of_rows.first.first.to_s}
      ensure
        connection.close
      end
    end
  end
end

describe "an INSERT another key stops before the rowid's REPLACE, against C SQLite 3.55.0 (#352)" do
  ReplaceSkippedInsertFixture::FIRES.each do |fired, extras|
    ReplaceSkippedInsertFixture::WRAPPERS.each do |place, wrapper|
      describe "with #{fired}, #{place}" do
        {"DO NOTHING", "DO UPDATE SET b = 9"}.each do |clause|
          insert = "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) #{clause}"
          {"IGNORE", "FAIL"}.each do |action|
            script = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT #{action}") + [ReplaceSkippedInsertFixture::ROWS] + extras + [wrapper, insert].compact
            ReplaceDifferential.check("#{action} keeps the row and its entries: ON CONFLICT(a) #{clause}", script)
            if SQLiteEngineReferenceLibrary.linked?
              it "#{action} changes no row: ON CONFLICT(a) #{clause}" do
                children = fired == "a cascade" ? ["c 1", "c 2"] : [] of String
                error = action == "FAIL" ? "UNIQUE constraint failed: t.b" : nil
                ReplaceSkippedInsertFixture.engine_result(script).should eq({error, 0_i64, ["t 1|1|1", "t 2|2|2", "t 3|3|3"] + children, "ok"})
              end
            end
          end
          {"", " ON CONFLICT ABORT", " ON CONFLICT ROLLBACK", " ON CONFLICT REPLACE"}.each do |action|
            ReplaceDifferential.check("b UNIQUE#{action} ends as in C: ON CONFLICT(a) #{clause}",
              ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", action) + [ReplaceSkippedInsertFixture::ROWS] + extras + [wrapper, insert, "SELECT * FROM t"].compact)
          end
        end
        # Nothing stops these: the replaced row held b itself, or nothing holds it.
        {"(1, 5, 1)", "(1, 5, 9)", "(8, 5, 2)", "(1, 1, 2)"}.each do |values|
          {"IGNORE", "FAIL"}.each do |action|
            ReplaceDifferential.check("#{action} ends as in C for #{values}",
              ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT #{action}") + [ReplaceSkippedInsertFixture::ROWS] + extras +
              [wrapper, "INSERT INTO t VALUES #{values} ON CONFLICT(a) DO NOTHING", "SELECT * FROM t"].compact)
          end
        end
      end
    end
  end

  # b is looked at before RESTRICT can refuse the delete, so a row that b stops
  # ends by b's own action. One past it, b = 9 is free and RESTRICT refuses.
  ReplaceSkippedInsertFixture::WRAPPERS.each do |place, wrapper|
    {"IGNORE", "FAIL"}.each do |action|
      {" ON CONFLICT(a) DO NOTHING", " ON CONFLICT(a) DO UPDATE SET b = 9", ""}.each do |clause|
        {"(1, 5, 2)", "(7, 7, 7), (1, 5, 2)", "(3, 5, 2)", "(1, 5, 9)"}.each do |values|
          ReplaceDifferential.check("RESTRICT on the replaced row ends as in C, b #{action}, #{values}#{clause}, #{place}",
            ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT #{action}") + [
              "PRAGMA foreign_keys = ON", "CREATE TABLE c(x REFERENCES t(id) ON DELETE RESTRICT)", ReplaceSkippedInsertFixture::ROWS,
              "INSERT INTO c VALUES (1)", wrapper, "INSERT INTO t VALUES #{values}#{clause}", "SELECT * FROM t", "SELECT * FROM c",
            ].compact)
        end
      end
    end
  end

  if SQLiteEngineReferenceLibrary.linked?
    describe "with an ON DELETE RESTRICT child of the row a REPLACE would delete" do
      restrict = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE") + [
        "PRAGMA foreign_keys = ON", "CREATE TABLE c(x REFERENCES t(id) ON DELETE RESTRICT)", ReplaceSkippedInsertFixture::ROWS, "INSERT INTO c VALUES (1)",
      ]
      rows = ["t 1|1|1", "t 2|2|2", "t 3|3|3", "c 1"]

      it "skips a row whose b is taken without an error" do
        result = ReplaceSkippedInsertFixture.engine_result(restrict + ["INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING"])
        result.should eq({nil, 0_i64, rows, "ok"})
      end

      it "refuses the delete when b is free" do
        result = ReplaceSkippedInsertFixture.engine_result(restrict + ["INSERT INTO t VALUES (1, 5, 9) ON CONFLICT(a) DO NOTHING"])
        result.should eq({"FOREIGN KEY constraint failed", 0_i64, rows, "ok"})
      end
    end
  end

  describe "in the other orders" do
    {"" => " ON CONFLICT REPLACE", " WITHOUT ROWID" => " ON CONFLICT REPLACE"}.each do |without_rowid, id|
      {"IGNORE", "FAIL", "ABORT", "ROLLBACK"}.each do |action|
        {
          "INSERT INTO t VALUES (1, 5, 2)",
          "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(b) DO NOTHING",
          "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(b) DO UPDATE SET a = 7",
          "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(id) DO NOTHING",
          "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING ON CONFLICT(b) DO NOTHING",
          "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING ON CONFLICT DO NOTHING",
          "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING ON CONFLICT DO UPDATE SET a = 7",
          "INSERT OR REPLACE INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING",
          "INSERT OR IGNORE INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING",
          "UPDATE t SET id = 1, b = 2 WHERE id = 3",
          "UPDATE t SET id = 1, a = 5, b = 2",
        }.each do |statement|
          ReplaceDifferential.check("b UNIQUE ON CONFLICT #{action}#{without_rowid}: #{statement}",
            ReplaceSkippedInsertFixture.table(id, "", " ON CONFLICT #{action}", without_rowid) + [ReplaceSkippedInsertFixture::ROWS, "BEGIN", statement, "SELECT * FROM t"])
        end
      end
      {"IGNORE", "FAIL", "ABORT", "ROLLBACK"}.each do |action|
        {"INSERT INTO t VALUES (8, 1, 2)", "INSERT INTO t VALUES (8, 1, 2) ON CONFLICT(id) DO NOTHING", "UPDATE t SET a = 1, b = 2 WHERE id = 3"}.each do |statement|
          ReplaceDifferential.check("a UNIQUE ON CONFLICT REPLACE, b #{action}#{without_rowid}: #{statement}",
            ReplaceSkippedInsertFixture.table("", " ON CONFLICT REPLACE", " ON CONFLICT #{action}", without_rowid) + [ReplaceSkippedInsertFixture::ROWS, "BEGIN", statement, "SELECT * FROM t"])
        end
      end
    end
    ReplaceDifferential.check("WITHOUT ROWID takes ON CONFLICT(a) DO NOTHING as an index like the others",
      ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE", " WITHOUT ROWID") + [ReplaceSkippedInsertFixture::ROWS, "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING", "SELECT * FROM t"])
  end

  if SQLiteEngineReferenceLibrary.linked?
    describe "with several rows in one statement" do
      # A row that is skipped or fails, (1, 5, 2), before and after rows that
      # are stored: (7, 7, 7) is new, (2, 6, 8) replaces row 2 and frees b = 2.
      {
        "after a stored row"                => {"(7, 7, 7), (1, 5, 2)", ["1|1|1", "2|2|2", "3|3|3", "7|7|7"], 1_i64},
        "before a stored row"               => {"(1, 5, 2), (7, 7, 7)", ["1|1|1", "2|2|2", "3|3|3", "7|7|7"], 1_i64},
        "between a stored and a replacing"  => {"(7, 7, 7), (1, 5, 2), (2, 6, 8)", ["1|1|1", "2|6|8", "3|3|3", "7|7|7"], 2_i64},
        "after a row that replaces another" => {"(3, 6, 8), (1, 5, 2)", ["1|1|1", "2|2|2", "3|6|8"], 1_i64},
        "twice"                             => {"(1, 5, 2), (3, 5, 2)", ["1|1|1", "2|2|2", "3|3|3"], 0_i64},
      }.each do |description, (values, rows, changes)|
        {"DO NOTHING", "DO UPDATE SET b = 9"}.each do |clause|
          it "IGNORE skips one row alone, #{description}: ON CONFLICT(a) #{clause}" do
            schema = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE")
            result = ReplaceSkippedInsertFixture.engine_result(schema + [ReplaceSkippedInsertFixture::ROWS, "INSERT INTO t VALUES #{values} ON CONFLICT(a) #{clause}"])
            result.should eq({nil, changes, rows.map { |row| "t #{row}" }, "ok"})
          end
        end
      end

      it "goes on past a row DO UPDATE took" do
        schema = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE")
        values = "(9, 3, 9), (1, 5, 2), (8, 8, 8)"
        result = ReplaceSkippedInsertFixture.engine_result(schema + [ReplaceSkippedInsertFixture::ROWS, "INSERT INTO t VALUES #{values} ON CONFLICT(a) DO UPDATE SET b = 33"])
        result.should eq({nil, 2_i64, ["t 1|1|1", "t 2|2|2", "t 3|3|33", "t 8|8|8"], "ok"})
      end
    end

    # The first row replaces row 3, whose child waits for COMMIT and whose
    # trigger writes the log; the second is stopped before it deletes row 1.
    describe "after an earlier row with its own REPLACE, trigger and deferred child" do
      {nil, "BEGIN", "SAVEPOINT s"}.each do |wrapper|
        {"IGNORE", "FAIL"}.each do |action|
          it "#{action} stops the second row alone#{", after #{wrapper}" if wrapper}" do
            ReplaceDifferential.with_pair do |pair|
              session = pair.session
              setup = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT #{action}") + [
                "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON",
                "CREATE TABLE c(x REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED)",
                "CREATE TRIGGER r AFTER DELETE ON t BEGIN INSERT INTO log VALUES (old.id); END",
                ReplaceSkippedInsertFixture::ROWS, "INSERT INTO c VALUES (1), (3)", wrapper,
              ].compact
              setup.each { |sql| ReplaceDifferential.engine_step(pair, sql).first.outcome.error.should be_nil }
              total = session.total_changes
              step = ReplaceDifferential.engine_step(pair, "INSERT INTO t VALUES (3, 33, 30), (1, 5, 2) ON CONFLICT(a) DO NOTHING").first
              if wrapper
                step.outcome.error.should eq(action == "FAIL" ? "UNIQUE constraint failed: t.b" : nil)
                {step.changes, session.total_changes - total, session.last_insert_rowid}.should eq({1, 2, 3})
                # The child of row 3's old key alone waits for COMMIT.
                session.lost_parents.size.should eq(1)
                ReplaceDifferential.engine_step(pair, "UPDATE c SET x = 33 WHERE x = 3").first.outcome.error.should be_nil
                ReplaceDifferential.engine_step(pair, wrapper == "BEGIN" ? "COMMIT" : "RELEASE s").first.outcome.error.should be_nil
                rows = ReplaceDifferential.engine_step(pair, "SELECT * FROM t").first.outcome.list_of_rows.map(&.join("|"))
                rows.should eq(["1|1|1", "2|2|2", "3|33|30"])
                ReplaceDifferential.engine_step(pair, "SELECT x FROM log").first.outcome.list_of_rows.should eq([[3_i64] of ReplaceDifferential::Value])
              else
                # The first row's violation refuses the statement's own commit.
                step.outcome.error.should eq("FOREIGN KEY constraint failed")
                rows = ReplaceDifferential.engine_step(pair, "SELECT * FROM t").first.outcome.list_of_rows.map(&.join("|"))
                rows.should eq(["1|1|1", "2|2|2", "3|3|3"])
              end
              connection = SQLiteQueryOracle::Connection.new(pair.engine_path)
              connection.query("PRAGMA integrity_check").list_of_rows.first.first.should eq("ok")
              connection.close
            end
          end
        end
      end
    end

    # The trigger of the replaced row takes the key itself, so the look at every
    # key after the triggers refuses the statement, whatever b's own action.
    it "keeps the row and fails when its own trigger caused the conflict" do
      script = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE") + [
        ReplaceSkippedInsertFixture::ROWS, "PRAGMA recursive_triggers = ON",
        "CREATE TRIGGER r AFTER DELETE ON t BEGIN INSERT INTO t VALUES (50, 50, 9); END",
        "BEGIN", "INSERT INTO t VALUES (1, 5, 9) ON CONFLICT(a) DO NOTHING",
      ]
      ReplaceSkippedInsertFixture.engine_result(script).should eq({"UNIQUE constraint failed: t.b", 0_i64, ["t 1|1|1", "t 2|2|2", "t 3|3|3"], "ok"})
    end

    # b stops the row before the trigger with RAISE(IGNORE) could run.
    ["BEFORE", "AFTER"].each do |time|
      it "keeps the row when its #{time} DELETE trigger raises IGNORE" do
        script = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE") + [
          ReplaceSkippedInsertFixture::ROWS, "PRAGMA recursive_triggers = ON",
          "CREATE TRIGGER r #{time} DELETE ON t BEGIN INSERT INTO log VALUES (old.id); SELECT RAISE(IGNORE); END",
          "BEGIN", "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING",
        ]
        ReplaceSkippedInsertFixture.engine_result(script).should eq({nil, 0_i64, ["t 1|1|1", "t 2|2|2", "t 3|3|3"], "ok"})
      end
    end
  end

  # #375: the key that stops the INSERT is looked at before the delete, so
  # neither child table's action runs, nor the trigger with RAISE(IGNORE).
  ["BEFORE", "AFTER"].each do |time|
    {"SET NULL" => "UPDATE", "CASCADE" => "DELETE"}.each do |action, event|
      {"IGNORE" => nil, "FAIL" => "UNIQUE constraint failed: t.b"}.each do |stops, error|
        script = ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT #{stops}") + [
          "PRAGMA foreign_keys = ON", "CREATE TABLE c(x REFERENCES t(id) ON DELETE SET NULL)",
          "CREATE TABLE e(q REFERENCES t(id) ON DELETE #{action} DEFERRABLE INITIALLY DEFERRED)", ReplaceSkippedInsertFixture::ROWS,
          "INSERT INTO c VALUES (1), (1), (2)", "INSERT INTO e VALUES (1), (1), (3)",
          "CREATE TRIGGER r #{time} #{event} ON e BEGIN INSERT INTO log VALUES (old.q); SELECT RAISE(IGNORE); END",
          "BEGIN", "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING",
        ]
        description = "a #{time} trigger's RAISE(IGNORE) in ON DELETE #{action} before b #{stops} stops the row"
        ReplaceDifferential.check("the row stays as in C: #{description}", script)
        if SQLiteEngineReferenceLibrary.linked?
          it "leaves both child tables alone: #{description}" do
            rows = ["t 1|1|1", "t 2|2|2", "t 3|3|3", "c 1", "c 1", "c 2", "e 1", "e 1", "e 3"]
            ReplaceSkippedInsertFixture.engine_result(script).should eq({error, 0_i64, rows, "ok"})
          end
        end
      end
    end
  end

  # An error of the delete itself ends the statement as in C, whose FAIL keeps
  # what was done so far.
  {nil, "BEGIN", "SAVEPOINT s"}.each do |wrapper|
    {"RAISE(FAIL, 'x')", "RAISE(ROLLBACK, 'x')", "RAISE(ABORT, 'x')"}.each do |raised|
      ["BEFORE", "AFTER"].each do |time|
        ReplaceDifferential.check("a #{time} DELETE trigger's #{raised} ends as in C#{", after #{wrapper}" if wrapper}",
          ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE") + [
            ReplaceSkippedInsertFixture::ROWS, "PRAGMA recursive_triggers = ON",
            "CREATE TRIGGER r #{time} DELETE ON t BEGIN INSERT INTO log VALUES (old.id); SELECT #{raised}; END",
            wrapper, "INSERT INTO t VALUES (7, 7, 7), (1, 5, 2) ON CONFLICT(a) DO NOTHING", "SELECT * FROM t", "INSERT INTO t VALUES (8, 8, 8)",
          ].compact)
      end
    end
    {"RESTRICT", "NO ACTION"}.each do |action|
      ReplaceDifferential.check("a cascade that ends in #{action} fails as in C#{", after #{wrapper}" if wrapper}", [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE, b UNIQUE ON CONFLICT IGNORE)",
        "CREATE TABLE c(x INTEGER PRIMARY KEY REFERENCES t(id) ON DELETE CASCADE)", "CREATE TABLE g(y REFERENCES c(x) ON DELETE #{action})",
        "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)", "INSERT INTO c VALUES (1)", "INSERT INTO g VALUES (1)",
        wrapper, "INSERT INTO t VALUES (1, 5, 9) ON CONFLICT(a) DO NOTHING", "SELECT * FROM t", "SELECT * FROM c",
      ].compact)
    end
  end
  {"ROLLBACK TO s", "RELEASE s"}.each do |ending|
    ReplaceDifferential.check("a stored row inside a savepoint goes with it as in C: #{ending}",
      ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE") + [
        ReplaceSkippedInsertFixture::ROWS, "SAVEPOINT s", "INSERT INTO t VALUES (1, 5, 1) ON CONFLICT(a) DO NOTHING",
        ending, "SELECT * FROM t", "INSERT INTO t VALUES (1, 6, 6) ON CONFLICT(a) DO NOTHING", "COMMIT",
      ])
  end

  # C stores this soundly: the cascade takes the row that held b.
  ReplaceDifferential.check("stores the row when the REPLACE's cascade freed the key", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE, b UNIQUE ON CONFLICT IGNORE, p REFERENCES t(id) ON DELETE CASCADE)",
    "INSERT INTO t VALUES (1, 1, 1, NULL), (2, 2, 2, 1)",
    "INSERT INTO t VALUES (1, 5, 2, NULL) ON CONFLICT(a) DO NOTHING", "SELECT * FROM t",
  ])

  ReplaceDifferential.check("writes go on after a skipped row",
    ReplaceSkippedInsertFixture.table(" ON CONFLICT REPLACE", "", " ON CONFLICT IGNORE") + [
      ReplaceSkippedInsertFixture::ROWS, "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING", "BEGIN", "INSERT INTO t VALUES (8, 8, 8)", "COMMIT",
    ])

  ReplaceDifferential.check("a skipped row leaves no deferred violation for COMMIT", [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE, b UNIQUE ON CONFLICT IGNORE)",
    "CREATE TABLE c(x REFERENCES t(id) DEFERRABLE INITIALLY DEFERRED)",
    "INSERT INTO t VALUES (1, 1, 1), (2, 2, 2)", "INSERT INTO c VALUES (1)",
    "BEGIN", "INSERT INTO t VALUES (1, 5, 2) ON CONFLICT(a) DO NOTHING", "COMMIT", "SELECT * FROM t", "SELECT * FROM c",
  ])
end
