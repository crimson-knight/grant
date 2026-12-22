require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/trigger_differential"

# RAISE(IGNORE) in a trigger that a foreign key action fires (#375), against C
# SQLite 3.51.0: it ends the work on one child row, and the action, the other
# children and the outer statement go on. Every statement's rows, error,
# changes() and total_changes() are compared, then both files.
module RaiseIgnoreInActionFixture
  # The statement that runs the action, and the event it is for the child.
  STATEMENTS = {
    "ON DELETE" => "DELETE FROM t WHERE id = 1",
    "ON UPDATE" => "UPDATE t SET id = 5 WHERE id = 1",
  }

  # Which of the three children of row 1 the trigger ignores.
  IGNORED = {"the first child" => 1, "a middle child" => 2, "the last child" => 3}

  READS = [
    "SELECT * FROM t ORDER BY id",
    "SELECT * FROM c ORDER BY y",
    "SELECT * FROM log ORDER BY rowid",
    "PRAGMA foreign_key_check",
  ]

  # Two parents, three children of the first, and AFTER triggers on the parent
  # that log, so a statement cut short shows in the log.
  def self.schema(key : String) : Array(String)
    [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE t(id INTEGER PRIMARY KEY)",
      "CREATE TABLE c(x DEFAULT 9 REFERENCES t(id) #{key}, y)",
      "CREATE TABLE log(a, b)",
      "INSERT INTO t VALUES (1), (9)",
      "INSERT INTO c VALUES (1, 1), (1, 2), (1, 3)",
      "CREATE TRIGGER t_deleted AFTER DELETE ON t BEGIN INSERT INTO log VALUES ('deleted', old.id); END",
      "CREATE TRIGGER t_updated AFTER UPDATE ON t BEGIN INSERT INTO log VALUES ('updated', old.id); END",
    ]
  end

  # Two child tables of t, in the order *names* gives. The trigger ignores rows of
  # e; c has no trigger, so its action has to run whatever e's trigger does.
  def self.two_children(names : Array(String), key_of_c : String, key_of_e : String) : Array(String)
    keys = {"c" => key_of_c, "e" => key_of_e}
    ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, v)", "CREATE TABLE log(a, b)"] +
      names.map { |name| "CREATE TABLE #{name}(x DEFAULT 9 REFERENCES t(id) #{keys[name]}, y)" } +
      ["INSERT INTO t VALUES (1, 'old'), (8, 'mover'), (9, 'other')", "INSERT INTO c VALUES (1, 1), (1, 2), (9, 3)", "INSERT INTO e VALUES (1, 1), (1, 2), (9, 3)"]
  end

  # Registers one example that runs *list_of_statements* on both sides.
  def self.check(description : String, list_of_statements : Array(String)) : Nil
    unless SQLiteEngineReferenceLibrary.linked?
      pending SQLiteEngineReferenceLibrary.pending_reason(description)
      return
    end
    it description do
      report = TriggerReport.new
      work = File.join(Dir.tempdir, "grant-raise-ignore-#{Random::Secure.hex(6)}")
      begin
        TriggerDifferential.new(report, work).run(TriggerScenario.new(description, list_of_statements))
      ensure
        FileUtils.rm_rf(work)
      end
      report.list_of_unexpressed.should eq([] of String)
      report.list_of_differences.should eq([] of String)
    end
  end
end

describe "RAISE(IGNORE) in a trigger a foreign key action fires, against C SQLite (#375)" do
  RaiseIgnoreInActionFixture::STATEMENTS.each do |event, statement|
    ["CASCADE", "SET NULL", "SET DEFAULT"].each do |action|
      describe "#{event} #{action}" do
        child_event = event == "ON DELETE" && action == "CASCADE" ? "DELETE" : "UPDATE"
        schema = RaiseIgnoreInActionFixture.schema("#{event} #{action}")
        ["BEFORE", "AFTER"].each do |time|
          RaiseIgnoreInActionFixture::IGNORED.each do |child, number|
            RaiseIgnoreInActionFixture.check("ends only #{child} in a #{time} trigger", schema + [
              "CREATE TRIGGER d #{time} #{child_event} ON c WHEN old.y = #{number} BEGIN " \
              "INSERT INTO log VALUES ('child', old.y); SELECT RAISE(IGNORE); INSERT INTO log VALUES ('unreached', old.y); END",
              statement,
            ] + RaiseIgnoreInActionFixture::READS)
          end
          RaiseIgnoreInActionFixture.check("ends every child in a #{time} trigger", schema + [
            "CREATE TRIGGER d #{time} #{child_event} ON c BEGIN SELECT RAISE(IGNORE); END",
            statement,
          ] + RaiseIgnoreInActionFixture::READS)
        end
      end
    end
  end

  describe "the statement around the action" do
    RaiseIgnoreInActionFixture.check("succeeds when the ignored child was given another parent",
      RaiseIgnoreInActionFixture.schema("ON DELETE CASCADE") + [
        "CREATE TRIGGER d BEFORE DELETE ON c WHEN old.y = 2 BEGIN UPDATE c SET x = 9 WHERE y = 2; SELECT RAISE(IGNORE); END",
        "DELETE FROM t WHERE id = 1",
      ] + RaiseIgnoreInActionFixture::READS)

    RaiseIgnoreInActionFixture.check("goes on to its next rows",
      RaiseIgnoreInActionFixture.schema("ON DELETE CASCADE") + [
        "INSERT INTO c VALUES (9, 4), (9, 5)",
        "CREATE TRIGGER d AFTER DELETE ON c WHEN old.y IN (1, 4) BEGIN SELECT RAISE(IGNORE); END",
        "DELETE FROM t",
      ] + RaiseIgnoreInActionFixture::READS)

    RaiseIgnoreInActionFixture.check("leaves an ignored child of a deferred key for the COMMIT to refuse",
      RaiseIgnoreInActionFixture.schema("ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED") + [
        "CREATE TRIGGER d BEFORE DELETE ON c WHEN old.y = 2 BEGIN SELECT RAISE(IGNORE); END",
        "BEGIN",
        "DELETE FROM t WHERE id = 1",
      ] + RaiseIgnoreInActionFixture::READS + [
        "COMMIT",
        "DELETE FROM c WHERE y = 2",
        "COMMIT",
      ] + RaiseIgnoreInActionFixture::READS)
  end

  # #398's review: with the parent's key back in place after a REPLACE, no foreign
  # key check shows that the other child table missed its action.
  describe "with a second child table" do
    {"DELETE" => "DELETE FROM t WHERE id = 1", "REPLACE" => "INSERT OR REPLACE INTO t VALUES (1, 'new')",
     "UPDATE" => "UPDATE t SET id = 5 WHERE id = 1", "UPDATE OR REPLACE" => "UPDATE OR REPLACE t SET id = 1 WHERE id = 8"}.each do |verb, statement|
      event = verb == "UPDATE" ? "ON UPDATE" : "ON DELETE"
      ["SET NULL", "SET DEFAULT", "CASCADE"].each do |action|
        ["", " DEFERRABLE INITIALLY DEFERRED"].each do |deferral|
          ["BEFORE", "AFTER"].each do |time|
            [["c", "e"], ["e", "c"]].each do |names|
              [nil, "BEGIN"].each do |wrapper|
                child_event = event == "ON DELETE" ? "DELETE" : "UPDATE"
                description = "#{verb} runs #{event} #{action}#{deferral.downcase} past a #{time} trigger, #{names.join(" before ")}#{", in a transaction" if wrapper}"
                RaiseIgnoreInActionFixture.check(description,
                  RaiseIgnoreInActionFixture.two_children(names, "#{event} #{action}#{deferral}", "#{event} CASCADE#{deferral}") +
                  ["CREATE TRIGGER r #{time} #{child_event} ON e BEGIN INSERT INTO log VALUES ('e', old.y); SELECT RAISE(IGNORE); END",
                   wrapper, statement, "SELECT * FROM e ORDER BY y"].compact +
                  RaiseIgnoreInActionFixture::READS + [wrapper && "COMMIT", "SELECT * FROM t"].compact)
              end
            end
          end
        end
      end
    end
  end

  describe "nested actions" do
    ["BEFORE", "AFTER"].each do |time|
      RaiseIgnoreInActionFixture.check("ends one grandchild in a #{time} trigger, and its own parent goes on",
        RaiseIgnoreInActionFixture.schema("ON DELETE CASCADE") + [
          "CREATE UNIQUE INDEX c_y ON c(y)",
          "CREATE TABLE g(z REFERENCES c(y) ON DELETE SET NULL, w)",
          "INSERT INTO g VALUES (1, 1), (2, 2), (2, 3), (3, 4)",
          "CREATE TRIGGER c_deleted AFTER DELETE ON c BEGIN INSERT INTO log VALUES ('child', old.y); END",
          "CREATE TRIGGER d #{time} UPDATE ON g WHEN old.w = 2 BEGIN SELECT RAISE(IGNORE); END",
          "DELETE FROM t WHERE id = 1",
          "SELECT * FROM g ORDER BY w",
        ] + RaiseIgnoreInActionFixture::READS)

      RaiseIgnoreInActionFixture.check("ends one child in a #{time} trigger whose table names itself", [
        "PRAGMA foreign_keys = ON",
        "PRAGMA recursive_triggers = ON",
        "CREATE TABLE n(id INTEGER PRIMARY KEY, up REFERENCES n(id) ON DELETE CASCADE)",
        "CREATE TABLE log(a)",
        "INSERT INTO n VALUES (1, NULL), (2, 1), (3, 1), (4, 2), (5, 3), (6, NULL)",
        "CREATE TRIGGER d #{time} DELETE ON n WHEN old.id = 4 BEGIN SELECT RAISE(IGNORE); END",
        "CREATE TRIGGER e AFTER DELETE ON n BEGIN INSERT INTO log VALUES (old.id); END",
        "DELETE FROM n WHERE id = 1",
        "SELECT * FROM n ORDER BY id",
        "SELECT * FROM log ORDER BY rowid",
        "PRAGMA foreign_key_check",
      ])
    end
  end

  # The control: the statement's own table, where RAISE(IGNORE) already ended
  # only the row.
  describe "on the statement's own table" do
    RaiseIgnoreInActionFixture::STATEMENTS.each do |event, statement|
      ["BEFORE", "AFTER"].each do |time|
        RaiseIgnoreInActionFixture.check("ends the row in a #{time} #{event.lchop("ON ")} trigger",
          RaiseIgnoreInActionFixture.schema("#{event} CASCADE") + [
            "CREATE TRIGGER d #{time} #{event.lchop("ON ")} ON t WHEN old.id = 1 BEGIN SELECT RAISE(IGNORE); END",
            statement,
            statement.sub("id = 1", "id = 9").sub("SET id = 5", "SET id = 6"),
          ] + RaiseIgnoreInActionFixture::READS)
      end
    end
  end
end
