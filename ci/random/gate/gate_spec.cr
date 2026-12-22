require "spec"
require "./known_faults"
require "./own_result"
require "./replace_gate"
require "./self_references"

# Tests of the deciding script. GATE and PATCHED name the two builds of gate.cr.
private def answer(names = [] of String, difference : String? = nil) : ReplaceGate::Answer
  ReplaceGate::Answer.new(names, difference)
end

private def causes(pinned : ReplaceGate::Answer, patched : ReplaceGate::Answer, fault : String? = nil) : Array(String)?
  ReplaceGate.causes(pinned, -> { fault }) { patched }
end

private def run_gate(*arguments : String) : {Int32, String}
  output = IO::Memory.new
  status = Process.run(ENV["GATE"], arguments.to_a, output: output, error: output)
  {status.exit_code, output.to_s}
end

private def with_program(text : String, & : String ->) : Nil
  path = File.tempname("gate", ".sh")
  File.write(path, text, perm: 0o755)
  yield path
ensure
  File.delete?(path) if path
end

# The old copy of a row that refers to itself hides that c lost its parent (#471).
# C stores the same row without a parent.
private def own_copy : Array(String)
  ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)",
   "CREATE TABLE c(x REFERENCES t(b), y)", "INSERT INTO t VALUES (2, 2, 2, 2)", "INSERT INTO c VALUES (2, 2)", "UPDATE t SET a = 2, b = 7 WHERE id = 2"]
end

# Whether the tested commit leaves a row without its parent after *statements*.
# A commit with #421 or #422 solved does not, and then no cause is due.
private def stores?(statements : Array(String)) : Bool
  ReplaceDifferential.with_pair do |pair|
    statements.each { |sql| ReplaceDifferential.engine_step(pair, sql) }
    !ReplaceGate.checks_of(pair.engine_path)[:violations].empty?
  end
end

private def should_name(statements : Array(String), cause : String) : Nil
  OwnResult.fault(statements).try(&.cause).should eq(stores?(statements) ? cause : nil)
end

# A fault planted in the engine: right after one statement, outside a
# transaction, another one runs in the same session with its foreign keys OFF; or
# one statement is refused for a foreign key, whatever the rows are.
module PlantedFault
  REFUSED = "FOREIGN KEY constraint failed"
  @@statement : String? = nil
  @@refused : String? = nil
  @@fault = ""

  def self.refusing(statement : String, &) : Nil
    @@refused = statement
    yield
  ensure
    @@refused = nil
  end

  def self.refuses?(session : Grant::SQLiteEngine::Query::Session, sql : String) : Bool
    sql == @@refused && session.foreign_keys?
  end

  def self.refusal : SQLiteQueryOracle::Outcome
    SQLiteQueryOracle::Outcome.new([] of String, ([] of Array(SQLiteQueryOracle::Value)), REFUSED, [] of Bool)
  end

  def self.after(statement : String, fault : String, &) : Nil
    @@statement, @@fault = statement, fault
    yield
  ensure
    @@statement = nil
  end

  def self.plant(session : Grant::SQLiteEngine::Query::Session, sql : String) : Nil
    return unless sql == @@statement && session.foreign_keys? && !session.in_transaction?
    ["PRAGMA foreign_keys = OFF", @@fault, "PRAGMA foreign_keys = ON"].each do |step|
      SQLiteQueryOracle.engine_query(session, step).error.try { |error| raise "#{step}: #{error}" }
    end
  end
end

module SQLiteQueryOracle
  def self.engine_query(session : Grant::SQLiteEngine::Query::Session, sql : String,
                        parameters : Array(Value) = [] of Value, row_limit : Int32 = 100_000) : Outcome
    return PlantedFault.refusal if PlantedFault.refuses?(session, sql)
    previous_def.tap { |result| PlantedFault.plant(session, sql) unless result.error }
  end
end

module ReplaceDifferential
  def self.engine_step(pair : SQLiteWriteOracle::Pair, sql : String) : {StepResult, Int32}
    if PlantedFault.refuses?(pair.session, sql)
      return {StepResult.new(PlantedFault.refusal, pair.session.changes, pair.session.last_insert_rowid, 0_i64), 19}
    end
    previous_def.tap { |(result, _)| PlantedFault.plant(pair.session, sql) unless result.outcome.error }
  end
end

describe OwnResult do
  # The two that hold for a correct engine: with foreign_keys OFF any engine
  # writes the row.
  written = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a, d)", "CREATE TABLE c(x REFERENCES t(id))", "INSERT INTO c VALUES (7)"]

  it "finds a row without its parent after the statement that wrote it, whatever the engine refuses" do
    fault = OwnResult.fault(written + ["INSERT INTO t(id) VALUES (1)"], always: true)
    fault.try { |found| {found.statement, found.text} }.should eq({written.last, "rows without a parent: c|1|t|0"})
    OwnResult.fault(written[0..2] + ["INSERT INTO t(id) VALUES (7)", written.last], always: true).should be_nil
  end

  # Seed 4720143. The row waits for its parent when defer_foreign_keys goes OFF,
  # and no statement after it wrote it.
  waiting = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, n, d REFERENCES t(id) DEFERRABLE INITIALLY DEFERRED)", "CREATE TABLE c(x REFERENCES t(a), y)",
             "INSERT INTO t(id, a, b, n) VALUES (3, 3, 3, 0)", "INSERT INTO c VALUES (3, 0)", "BEGIN", "PRAGMA defer_foreign_keys = ON", "UPDATE t SET a = 8 WHERE id = 3", "PRAGMA defer_foreign_keys = OFF"]

  it "does not count a row that waits when defer_foreign_keys goes OFF" do
    OwnResult.judging(waiting) { OwnResult.faults(waiting + ["UPDATE t SET n = 2 WHERE id = 2"]) }.should be_empty
  end

  it "judges a COMMIT by the file it leaves, and a refused one not at all" do
    [["COMMIT"], ["COMMIT", "SELECT 1", "UPDATE t SET n = 2 WHERE id = 2"], ["COMMIT", "UPDATE t SET a = 3", "COMMIT"]].each do |last|
      OwnResult.judging(waiting) { OwnResult.fault(waiting + last) }.nil?.should eq(!stores?(waiting + last))
    end
  end

  # Seed 4731505: C damages the index over d here, and the row has no entry in it.
  it "finds a row that a damaged index hides" do
    list = SelfReferences.workload("actions", 4731505)
    list[10].should eq("UPDATE OR REPLACE t SET a = 9 WHERE id = 2")
    OwnResult.judging(list) { OwnResult.again(list, 10, 10, by: OwnResult::Judge::C) }.should match(/\At\|\d\|1\|t\z/)
  end

  # Seed 4738801: the last release stops at statement 18 and commits other rows.
  it "holds no refusal against rows another version never had" do
    list = SelfReferences.workload("actions", 4738801)
    list[18].should eq("UPDATE OR REPLACE t SET b = 2 WHERE id = 3")
    OwnResult.judging(list) { OwnResult.faults(list) }.select { |fault| !fault.expected? && fault.statement == "COMMIT" }.should be_empty
  end

  it "asks the last release about a refusal of rows that are sound" do
    # Seed 30229: a trigger moves the key of the row REPLACE deletes.
    list = SelfReferences.workload("focused", 30229)
    list_of_faults = OwnResult.judging(list) { OwnResult.wrong_refusals(list) }
    list_of_faults.map(&.cause).should contain(OwnResult::C_REFUSES_TOO)
    list_of_faults.all?(&.expected?).should be_true
  end

  # The engine and the last release both refuse a valid UPDATE. Neither an old row
  # without its parent in C's file, nor a trigger that writes t, nor the last
  # release may excuse it.
  describe "a valid UPDATE of a row that names itself, refused in both versions" do
    update = "UPDATE t SET a = 3, d = 3 WHERE id = 2"
    tables = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a))", "CREATE TABLE c(x REFERENCES t(a))",
              "INSERT INTO t VALUES (1, 1, NULL), (2, 2, 2)"]
    old_orphan = "INSERT INTO c VALUES (9)"
    trigger = "CREATE TRIGGER r0 BEFORE UPDATE ON t WHEN old.id = 2 BEGIN UPDATE t SET a = 5 WHERE id = 1; END"
    keys_on = "PRAGMA foreign_keys = ON"
    {
      "with every parent there"               => tables + [keys_on, update],
      "beside an old row without its parent"  => tables + [old_orphan, keys_on, update],
      "beside it, with a trigger that writes" => tables + [old_orphan, trigger, keys_on, update],
      "in a transaction beside it"            => tables + [old_orphan, keys_on, "BEGIN", update],
    }.each do |description, list|
      it "is red #{description}" do
        last = list.size.to_u32 - 1
        first = list.index("BEGIN").try(&.to_u32) || last
        # C carries it out and leaves no new row without its parent.
        OwnResult.again(list, first, last, by: OwnResult::Judge::C).should eq("")
        with_program("#!/bin/sh\ncat > /dev/null\nprintf '['\nfor one in 1 2 3 4 5 6 7 8 9; do printf '[\"#{PlantedFault::REFUSED}\",[]],'; done\nprintf '[\"#{PlantedFault::REFUSED}\",[]]]'\n") do |release|
          own = ENV["RELEASED"]
          ENV["RELEASED"] = release
          PlantedFault.refusing(update) do
            list_of_faults = OwnResult.judging(list) { OwnResult.faults(list) }
            list_of_faults.map(&.cause).should eq([OwnResult::NO_REASON])
            list_of_faults.first.expected?.should be_false
            OwnResult.intended_differences(list).should be_empty
            answer = ReplaceGate.answer(list)
            {answer.list_of_names, answer.difference.nil?}.should eq({[] of String, false})
          end
        ensure
          ENV["RELEASED"] = own
        end
      end
    end
  end

  # Seed 4753407: the REPLACE deletes row 3, which had no parent, and leaves row 2
  # without the same one. C counts one gone and one come, and accepts it. #491's
  # rule refuses it, and a refusal is as right as the row is new.
  it "tells a new row without its parent from an old one, though there are as many" do
    list = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(id) DEFERRABLE INITIALLY DEFERRED)", "INSERT INTO t VALUES (2, 2, 2, NULL), (3, 3, 3, 1)", "PRAGMA foreign_keys = ON",
            "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (2, 6, 3, 1)"]
    OwnResult.judging(list) do
      OwnResult.again(list, 4, 4, by: OwnResult::Judge::C).should eq("t|2|1|t")
      accepted = OwnResult.again(list, 4, 4, by: OwnResult::Judge::Engine) != OwnResult::REFUSED
      OwnResult.fault(list).try(&.cause).should eq(accepted ? OwnResult::OLD_ORPHAN : nil)
      PlantedFault.refusing(list.last) { OwnResult.wrong_refusals(list).map(&.cause).should eq([OwnResult::WRONG_IN_C]) }
    end
    PlantedFault.refusing(list.last) { ReplaceGate.answer(list).list_of_names.should eq(["CKeptAnOrphan"]) }
  end

  # Seed 4750222: C deletes the row that had no parent, which evens out its count,
  # and stores one with the same missing parent.
  it "names a refusal of an old row written again without its parent" do
    list = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(id) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED)",
            "INSERT INTO t VALUES (2, 2, 2, 9), (3, 3, 3, NULL)", "PRAGMA foreign_keys = ON", "INSERT OR REPLACE INTO t(id, a, b, d) VALUES (2, 3, 3, 9)"]
    OwnResult.judging(list) do
      OwnResult.again(list, 4, 4, by: OwnResult::Judge::C).should eq("")
      refuses = OwnResult.again(list, 4, 4, by: OwnResult::Judge::Engine) == OwnResult::REFUSED
      OwnResult.wrong_refusals(list).map(&.cause).should eq(refuses ? [OwnResult::WRITES_AN_ORPHAN] : [] of String)
      OwnResult.intended_differences(list).should eq(refuses ? {4_u32 => OwnResult::WRITES_AN_ORPHAN} : {} of UInt32 => String)
    end
    ReplaceGate.answer(list).list_of_names.should be_empty
  end

  # The other side: C stores the new row without its parent in this statement (a
  # deferred COMMIT it overlooks, #399 or #382), and the engine refuses it.
  it "names a refusal by the new row C stores, not by one from before" do
    workload = SelfReferences.workload("actions", 4730018)
    ReplaceGate.answer(workload).list_of_names.should contain("CKeptAnOrphan")
  end

  describe "an old row without a parent" do
    # The issue's script, and seed 4740728 with an immediate key.
    deferred = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, n, d REFERENCES t(id) DEFERRABLE INITIALLY DEFERRED)", "INSERT INTO t VALUES (1, 0, 99), (2, 0, NULL)", "PRAGMA foreign_keys = ON",
                "BEGIN", "UPDATE t SET n = 1 WHERE id = 1", "UPDATE t SET d = 98 WHERE id = 2", "DELETE FROM t WHERE id = 1", "COMMIT"]
    moved = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a) ON DELETE CASCADE)", "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE, y)",
             "INSERT INTO t(id, a, b, d) VALUES (1, 1, 1, NULL), (2, 2, 2, 1)", "INSERT INTO c VALUES (1, 1)", "INSERT INTO c VALUES (7, 2)",
             "CREATE TRIGGER r0 AFTER UPDATE ON t WHEN old.a = 1 BEGIN UPDATE t SET a = 7 WHERE id = old.id; END", "PRAGMA foreign_keys = ON", "UPDATE t SET b = 3"]
    cause = ->(list : Array(String)) { OwnResult.judging(list) { OwnResult.fault(list) }.try(&.cause) }

    it "names the new row it hides, when a deferred or an immediate key counts even" do
      {4_u32 => deferred, 8_u32 => moved}.each do |first, list|
        refuses = OwnResult.again(list, first, list.size.to_u32 - 1, by: OwnResult::Judge::Engine) == OwnResult::REFUSED
        cause.call(list).should eq(refuses ? nil : OwnResult::OLD_ORPHAN)
      end
    end

    it "names nothing without the old one" do
      sound = [deferred.map(&.sub("(1, 0, 99)", "(1, 0, NULL)")), moved[0..4] + moved[6..]]
      sound.each { |list| cause.call(list).should_not eq(OwnResult::OLD_ORPHAN) }
      # As if an engine stored the new row there.
      OwnResult.judging(sound[1]) { OwnResult.hidden_by_an_old_orphan?(sound[1], 7, 7, ["t|1|t"]) }.should be_false
    end

    it "names nothing when more came than went, or in another count" do
      OwnResult.evened_out?(["c|7|t"], ["t|1|t"], [] of String).should be_true
      OwnResult.evened_out?(["c|7|t"], ["t|1|t", "t|2|t"], [] of String).should be_false
      OwnResult.evened_out?(["c|7|t"], ["c|7|t", "t|1|t"], [] of String).should be_false
      OwnResult.evened_out?(["c|7|t"], ["t|1|t"], ["c"]).should be_false
      OwnResult.evened_out?(["c|7|t"], ["t|1|t"], nil).should be_true
      OwnResult.evened_out?([] of String, [] of String, nil).should be_false
      OwnResult.judging(moved) { OwnResult.hidden_by_an_old_orphan?(moved, 8, 8, ["t|1|t", "t|2|t"]) }.should be_false
    end

    it "names nothing that is stored with the old one cleaned as well" do
      # foreign_keys is still OFF, so the new row is stored whatever is counted.
      list = moved[0..6] + ["UPDATE c SET x = 8 WHERE x = 1"]
      OwnResult.judging(list) { OwnResult.hidden_by_an_old_orphan?(list, 7, 7, ["c|8|t"]) }.should be_false
    end
  end

  keys_off = "PRAGMA foreign_keys = OFF"
  keys_on = "PRAGMA foreign_keys = ON"

  it "tells a key equal only as a number from a row that is its own parent" do
    list = [keys_on, "CREATE TABLE t(id PRIMARY KEY, a TEXT UNIQUE, d REAL REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED)", "INSERT INTO t(id, a, d) VALUES (1, 5.0, 5)", "INSERT INTO t(id, a, d) VALUES (4, '5', x'35')"]
    OwnResult.judging(list) { OwnResult.fault(list) }.try(&.cause).should eq(stores?(list) ? OwnResult::EQUAL_NUMBER : nil)
  end

  it "knows the old rows again that a ROLLBACK brings back" do
    old = [keys_off, "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a))", "INSERT INTO t(id, a, d) VALUES (1, 1, 9)", keys_on, "BEGIN", "DELETE FROM t WHERE id = 1"]
    [old, old + ["ROLLBACK"], old + ["ROLLBACK", "INSERT INTO t(id, a, d) VALUES (2, 2, 2)"]].each do |list|
      OwnResult.judging(list) { OwnResult.fault(list) }.should be_nil
    end
  end

  # Seed 4760002.
  it "names a false error of DROP TABLE only for a table that refers to itself" do
    list = SelfReferences.workload("rebuild", 4760002)
    list[9].should eq("DROP TABLE t")
    stops = OwnResult.again(list, 9, 9, by: OwnResult::Judge::Engine).includes?("malformed")
    OwnResult.intended_differences(list)[9]?.should eq(stops ? OwnResult::DROPS_ITSELF : nil)
    plain = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(a)", "INSERT INTO t VALUES (1)", "DROP TABLE t"]
    OwnResult.intended_differences(plain).should be_empty
  end

  it "gives no number where the engine has none, and goes on" do
    ReplaceDifferential.with_pair do |pair|
      ReplaceDifferential.engine_step(pair, "CREATE TABLE t(a)")
      OwnResult.number(pair, "SELECT count(*) FROM t").should eq(0)
      OwnResult.number(pair, "SELECT count(*) FROM gone").should be_nil
      OwnResult.number(pair, "SELECT a FROM t").should be_nil
    end
  end

  # Seed 353069: the REPLACE's CASCADE deletes the child, whose trigger puts the
  # updated row in place again with another key.
  it "names an action that runs for the key a trigger gave the row" do
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE log(x)", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, b UNIQUE, d REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE)", "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE NO ACTION, y)",
            "INSERT INTO t VALUES (2, 2, 2, 2), (6, 5, NULL, 2)", "INSERT INTO c VALUES (2, 2)",
            "CREATE TRIGGER r0 AFTER DELETE ON c WHEN (SELECT count(*) FROM log) < 12 BEGIN INSERT INTO log VALUES ('r0'); INSERT OR REPLACE INTO t(id, a, b, d) VALUES (6, old.x, 4, 3); END", "UPDATE OR REPLACE t SET id = 2, a = 4 WHERE id = 6"]
    OwnResult.again(list, 7, 7, by: OwnResult::Judge::C).should eq(OwnResult::REFUSED)
    accepted = OwnResult.again(list, 7, 7, by: OwnResult::Judge::Engine).empty?
    OwnResult.intended_differences(list).should eq(accepted ? {7_u32 => OwnResult::KEY_IT_HAS_NOW} : {} of UInt32 => String)
  end

  # An engine that forgets the children which followed the trigger's key.
  it "stays red when the engine leaves the children of the new key behind" do
    tables = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a))", "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE, y)",
              "INSERT INTO t VALUES (1, 1, 1, NULL), (2, 2, 2, NULL)", "INSERT INTO c VALUES (1, 1)"]
    {"UPDATE t SET a = 9 WHERE id = 1" => "UPDATE c SET x = 5 WHERE y = 1", "DELETE FROM t WHERE id = 1" => "INSERT INTO c VALUES (5, 1)"}.each do |sql, fault|
      list = tables + ["CREATE TRIGGER r0 BEFORE #{sql.split.first} ON t WHEN old.a = 1 BEGIN UPDATE t SET a = 5 WHERE id = old.id; END;", "PRAGMA foreign_keys = ON", sql]
      OwnResult.judging(list) do
        OwnResult.faults(list).should be_empty
        OwnResult.intended_differences(list).should eq({6 => OwnResult::KEY_IT_HAS_NOW})
        PlantedFault.after(sql, fault) do
          OwnResult.action_on_the_key_it_has_now?(list, 6, 6).should be_false
          OwnResult.intended_differences(list).should be_empty
          OwnResult.faults(list).reject(&.expected?).map(&.text.sub(/c\|\d+\|/, "c|")).should eq(["rows without a parent: c|5|t"])
        end
      end
    end
  end

  it "mixes keys that are equal only as numbers in both orders, in one INSERT too" do
    list = (4770000_u64...4770300_u64).flat_map { |seed| SelfReferences.workload("numbers", seed) }
    list.should eq((4770000_u64...4770300_u64).flat_map { |seed| SelfReferences.workload("numbers", seed) })
    list.count(&.matches?(/VALUES \(\d, '5.0', .*\), \(\d, '5', /)).should be > 0
    list.count(&.matches?(/VALUES \(\d, '5', .*\), \(\d, '5.0', /)).should be > 0
    list.count(&.matches?(/UPDATE t SET a = .*, d = /)).should be > 0
  end

  # Seeds 4740955 and 4740095: the trigger changes the parent's key and the child
  # follows, or a child without a parent gets one, before the action runs.
  it "names the action for the key a BEFORE trigger gave the row only when C agrees step by step" do
    table = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a) ON DELETE CASCADE)"]
    rows = ["INSERT INTO t VALUES (1, 1, 1, NULL), (2, 2, 2, NULL)", "INSERT INTO c VALUES (1, 1), (5, 2)"]
    deleted = table + ["CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE, y)"] + rows +
              ["CREATE TRIGGER r0 BEFORE DELETE ON t WHEN old.a = 1 BEGIN UPDATE t SET a = 5 WHERE id = old.id; END;", "PRAGMA foreign_keys = ON", "DELETE FROM t WHERE id = 1"]
    changed = table + ["CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE SET NULL, y)"] + rows +
              ["CREATE TRIGGER r0 BEFORE UPDATE ON t WHEN old.a = 1 BEGIN UPDATE t SET a = 5 WHERE a = 1; END;", "PRAGMA foreign_keys = ON", "UPDATE OR REPLACE t SET a = 2 WHERE id = 1"]
    {deleted, changed}.each do |list|
      OwnResult.intended_differences(list).should eq({6 => OwnResult::KEY_IT_HAS_NOW})
      # The trigger's WHEN leaves the other row alone.
      OwnResult.intended_differences(list[0..5] + [list[6].sub("id = 1", "id = 2").sub("a = 2", "a = 9")]).should be_empty
      # Without the trigger, or with one that fires afterward, C and the engine agree.
      OwnResult.intended_differences(list[0..3] + list[5..6]).should be_empty
      OwnResult.intended_differences(list[0..3] + [list[4].sub("BEFORE", "AFTER")] + list[5..6]).should be_empty
    end
  end

  # The transaction's own COMMIT would be refused, so the rows are carried over.
  it "runs one statement alone from the rows of a transaction that waits" do
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)", "CREATE TABLE c(x REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED, y)",
            "INSERT INTO t VALUES (4, 1, NULL)", "BEGIN", "INSERT INTO c VALUES (8, 'it''s')", "UPDATE t SET id = 6"]
    OwnResult.judging(list) do
      by_c = ->(sql : String) { OwnResult.again(list + [sql], 4, 7, by: OwnResult::Judge::C, defers: true) }
      by_c.call("INSERT INTO t VALUES (7, 7, 1)").should eq("")
      by_c.call("INSERT INTO t VALUES (7, 7, 9)").should eq("t|7|9|t")
      by_c.call("INSERT INTO t VALUES (6, 7, 1)").should eq("UNIQUE constraint failed: t.id")
      OwnResult.again(list + ["INSERT INTO t VALUES (7, 7, 9)"], 4, 7, by: OwnResult::Judge::C).should eq(OwnResult::REFUSED)
      OwnResult.wrong_refusals(list + ["INSERT INTO t VALUES (7, 7, 9)"]).should be_empty
    end
  end

  # An UPDATE that moves both rows and replaces: C's recheck stops with an error.
  it "asks patched C where C stops with its false UNIQUE error" do
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT REPLACE, d REFERENCES t(a) ON DELETE SET DEFAULT)",
            "INSERT INTO t VALUES (2, 2, 2), (1, 1, 2)", "UPDATE t SET id = 2"]
    OwnResult.judging(list) do
      OwnResult.again(list, 3, 3, by: OwnResult::Judge::C, defers: true).should contain("UNIQUE constraint failed")
      OwnResult.again(list, 3, 3, by: OwnResult::Judge::Patched, defers: true).should match(/\At\|\d\|2\|t\z/)
    end
  end

  it "tells an old row without a parent that moves from a new one" do
    old = ["PRAGMA foreign_keys = OFF", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a))", "INSERT INTO t VALUES (1, 1, 7)", "PRAGMA foreign_keys = ON"]
    OwnResult.check_by_value(old).should contain("SELECT 't', id, +d, 't' FROM t NOT INDEXED WHERE d IS NOT NULL")
    OwnResult.judging(old) do
      by_c = ->(sql : String) { OwnResult.again(old + [sql], 4, 4, by: OwnResult::Judge::C, defers: true) }
      by_c.call("UPDATE t SET id = 2").should eq("")
      by_c.call("UPDATE t SET id = 2, d = NULL").should eq("")
      by_c.call("INSERT INTO t VALUES (3, 3, 7)").should eq("t|3|7|t")
      by_c.call("UPDATE t SET d = 8").should eq("t|1|8|t")
      # Another row lacks the same parent, and as many rows lack one as before.
      by_c.call("INSERT OR REPLACE INTO t VALUES (3, 1, 7)").should eq("t|3|7|t")
      by_c.call("INSERT OR REPLACE INTO t VALUES (1, 1, 7)").should eq("")
    end
    OwnResult.check.should eq(OwnResult::CHECK)
  end

  it "finds a row without its parent at the end of a workload, whatever the engine refuses" do
    ReplaceDifferential.with_pair do |pair|
      written.each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      reader = SQLiteQueryOracle::Connection.new(pair.engine_path)
      OwnResult.orphan_at_the_end(reader, [] of String).try(&.text).should eq("rows without a parent: c|1|t|0")
      OwnResult.orphan_at_the_end(reader, ["c|1|t|0"]).should be_nil
      reader.close
    end
  end

  # The tested commit may have the fault or not; the check must say what
  # foreign_key_check finds in the file.
  it "finds a row without its parent that C stores too, and names the cause" do
    stored = stores?(own_copy)
    [own_copy, own_copy[0..-2] + ["BEGIN", own_copy.last, "COMMIT"]].each do |statements|
      OwnResult.fault(statements).try(&.cause).should eq(stored ? OwnResult::OWN_COPY : nil)
      SelfReferences.fault(statements).nil?.should eq(!stored)
    end
  end

  it "finds nothing when foreign_keys is OFF" do
    OwnResult.fault(["PRAGMA foreign_keys = OFF"] + own_copy[1..]).should be_nil
  end

  own_key = "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b, d REFERENCES t(a) ON DELETE SET NULL)"

  it "puts a row whose parent its own REPLACE deleted down to #422, and one whose check was left out down to #421" do
    on = ["PRAGMA foreign_keys = ON", own_key]
    should_name(on + ["INSERT INTO t(id, a, d) VALUES (1, 1, NULL), (2, 2, NULL)", "UPDATE t SET d = 2 WHERE id = 1", "UPDATE OR REPLACE t SET id = 2 WHERE id = 1"], "#422, REPLACE in the statement")
    should_name(on + ["INSERT OR REPLACE INTO t(id, a, d) VALUES (1, 1, 7)"], "#421, REPLACE in the statement")
  end

  it "names the same cause inside a transaction, where another key still waits" do
    tables = ["PRAGMA foreign_keys = ON", own_key, "CREATE TABLE c(x REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED, y)"]
    write = "INSERT OR REPLACE INTO t(id, a, d) VALUES (1, 1, 7)"
    cause = OwnResult.fault(tables + ["BEGIN", "INSERT INTO c VALUES (8, 1)", write]).try(&.cause)
    cause.should eq(stores?(tables + [write]) ? "#421, REPLACE in the statement" : nil)
  end

  # C's connection is opened after CREATE TABLE log, and the row is written by
  # C's own rules: foreign_keys OFF, then ON.
  it "reports a row without its parent in a table created after C's connection was opened" do
    ReplaceDifferential.with_pair do |pair|
      ReplaceDifferential.engine_step(pair, "CREATE TABLE log(x)")
      reader = SQLiteQueryOracle::Connection.new(pair.engine_path)
      OwnResult.violations_in(reader).should be_empty
      [own_key, "INSERT INTO t(id, a, d) VALUES (1, 1, 7)"].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      OwnResult.violations_in(reader).should eq(["t|1|t|0"])
      reader.close
    end
  end

  it "names a trigger that changes t under the statement, and only one that does" do
    tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id UNIQUE, a UNIQUE, b, d)", "CREATE TABLE c(x REFERENCES t(a) ON DELETE CASCADE ON UPDATE CASCADE, y)",
              "INSERT INTO t(id, a) VALUES (1, 1), (3, 3)", "INSERT INTO c VALUES (1, 1), (3, 3)"]
    write = "UPDATE OR REPLACE t SET a = 3, b = 2 WHERE id = 1"
    should_name(tables + ["CREATE TRIGGER r0 BEFORE DELETE ON c BEGIN UPDATE t SET a = 5 WHERE id = 1; END", write], OwnResult::TRIGGER)
    OwnResult.fault(tables + ["CREATE TRIGGER r0 BEFORE DELETE ON c BEGIN SELECT 1; END", write]).should be_nil
    OwnResult.changes_t_in_a_trigger?(["CREATE TRIGGER r0 AFTER UPDATE ON t BEGIN INSERT INTO log VALUES (1); END", write]).should be_false
  end

  it "asks the last release about each row without its parent" do
    key = "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE %s)"
    rows = ["INSERT INTO t VALUES (2, 2, NULL), (1, 1, 2)", "UPDATE OR REPLACE t SET id = 2 WHERE id = 1"]
    default = ["PRAGMA foreign_keys = ON", key % "SET DEFAULT"] + rows
    OwnResult.again(default, 3, 3, by: OwnResult::Judge::Release).should eq(OwnResult::REFUSED)
    OwnResult.again(["PRAGMA foreign_keys = ON", key % "SET NULL"] + rows, 3, 3, by: OwnResult::Judge::Release).should eq(OwnResult::REFUSED)
    OwnResult.again(default[0..1] + ["INSERT INTO t VALUES (2, 2, 2)"], 2, 2, by: OwnResult::Judge::Release).should eq("")
  end

  it "knows a listed fault by its set, its seed, its text and its statement" do
    list = KnownFaults.parse("# comment\n\n#497 rebuild 12: pinned [] error: C => DROP TABLE t\n#376 rebuild 13: rows of c => UPDATE t SET a = 1\n")
    list.map(&.issue).should eq(["#497", "#376"])
    list.map(&.statement).should eq(["DROP TABLE t", "UPDATE t SET a = 1"])
    fault = "seed 12: pinned [] error: C \"x\"\n  at: DROP TABLE t"
    KnownFaults.issue_of(list, "rebuild", fault).should eq("#497")
    KnownFaults.issue_of(list, "rebuild", "seed 12: another text\n  at: DROP TABLE t").should be_nil
    KnownFaults.issue_of(list, "rebuild", fault.sub("DROP TABLE t", "DROP TABLE c")).should be_nil
    KnownFaults.issue_of(list, "rebuild", fault + "x").should be_nil
    KnownFaults.issue_of(list, "rebuild", "seed 12: pinned [] error: C").should be_nil
    KnownFaults.issue_of(list, "rebuild", fault.sub("seed 12", "seed 121")).should be_nil
    KnownFaults.issue_of(list, "orphans", fault).should be_nil
    # A listed fault that is gone, among the seeds that ran.
    KnownFaults.fixed(list, "rebuild", 12_u64...14_u64, [fault]).map(&.seed).should eq([13])
    KnownFaults.fixed(list, "rebuild", 12_u64...13_u64, [fault]).should be_empty
    KnownFaults.fixed(list, "rebuild", 12_u64...13_u64, [] of String).map(&.seed).should eq([12])
    KnownFaults.fixed(list, "orphans", 12_u64...14_u64, [fault]).should be_empty
    KnownFaults.parse("").should be_empty
    expect_raises(ArgumentError, "line 1") { KnownFaults.parse("rebuild 12") }
    expect_raises(ArgumentError, "line 1") { KnownFaults.parse("#497 rebuild 12: no statement") }
  end

  it "reads its own list, with no line twice" do
    KnownFaults::LIST.uniq.size.should eq(KnownFaults::LIST.size)
  end

  it "expects only a row of an open issue that the last release leaves too" do
    # A row the last release stores too is red until an issue names it.
    OwnResult::Fault.new("UPDATE", "rows", OwnResult::STORED_TOO, "c|1|t", 1).expected?.should be_false
    fault = ->(cause : String, released : String) { OwnResult::Fault.new("UPDATE", "rows", cause, released, 1).expected? }
    fault.call("#{OwnResult::OWN_PARENT}, REPLACE in the statement", "t|2|t|0").should be_true
    fault.call("#{OwnResult::OWN_PARENT}, REPLACE in the statement", OwnResult::REFUSED).should be_false
    fault.call("#{OwnResult::OWN_PARENT}, REPLACE in the statement", "").should be_false
    fault.call("#{OwnResult::SKIPPED_CHECK}, REPLACE in the statement", "t|2|t|0").should be_false
    fault.call(OwnResult::NOT_KNOWN, "t|2|t|0").should be_false
    fault.call(OwnResult::TRIGGER, "database disk image is malformed").should be_false
    fault.call(OwnResult::TRIGGER, "c|1|t|0").should be_true
    fault.call(OwnResult::NO_REASON, OwnResult::REFUSED).should be_false
    fault.call(OwnResult::C_REFUSES_TOO, OwnResult::REFUSED).should be_true
    fault.call(OwnResult::TRIGGER, OwnResult::REFUSED).should be_false
    fault.call(OwnResult::IGNORED, "c|1|t|0").should be_true
    fault.call(OwnResult::IGNORED, OwnResult::REFUSED).should be_false
    fault.call(OwnResult::WRONG_IN_C, "").should be_true
    fault.call(OwnResult::VALID_REFUSED, "").should be_false
  end

  it "goes on behind a row without its parent" do
    insert = "INSERT OR REPLACE INTO t(id, a, d) VALUES (%d, %d, %d)"
    list = ["PRAGMA foreign_keys = ON", own_key, insert % [1, 1, 7], "BEGIN", insert % [2, 2, 8], "COMMIT", insert % [3, 3, 3]]
    stored = stores?(list[0, 3])
    list_of_faults = OwnResult.faults(list).reject { |fault| fault.cause == OwnResult::WRONG_IN_C }
    list_of_faults.map(&.statement).should eq(stored ? [list[2], list[4]] : [] of String)
  end

  it "makes every script of KeyForms once, and refuses a number past the last" do
    KeyForms.form(0).should eq(KeyForms::DIMENSIONS.map(&.first))
    KeyForms.form(KeyForms::SIZE - 1).should eq(KeyForms::DIMENSIONS.map(&.last))
    Array.new(5000) { |number| KeyForms.form(number.to_u64) }.uniq!.size.should eq(5000)
    expect_raises(ArgumentError) { KeyForms.form(KeyForms::SIZE) }
    # Each script must reach its last statement: the rows go in without an error.
    (0_u64...KeyForms::SIZE).step(997) do |number|
      ReplaceDifferential.with_pair do |pair|
        KeyForms.statements(number)[0..-2].each { |sql| pair.c_connection.query(sql).error.should be_nil }
      end
    end
  end

  it "holds a refusal against the rows C leaves" do
    list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a))", "INSERT INTO t VALUES (1, 1, 7)", "BEGIN", "INSERT INTO t VALUES (2, 2, 8)", "COMMIT"]
    OwnResult.wrong_refusals(list).should be_empty
    cascade = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES t(id) ON DELETE CASCADE)", "INSERT INTO t VALUES (3, 3), (1, 3)"]
    judge = ->(sql : String, defers : Bool) { OwnResult.again(cascade + [sql], 3, 3, by: OwnResult::Judge::C, defers: defers) }
    # The CASCADE deletes row 1, the parent of the new row: refusing it is right.
    judge.call("INSERT OR REPLACE INTO t VALUES (3, 1)", true).should eq("t|3|t|0")
    judge.call("INSERT OR REPLACE INTO t VALUES (3, 1)", false).should eq(OwnResult::REFUSED)
    judge.call("INSERT OR REPLACE INTO t VALUES (3, 3)", true).should eq("")
    judge.call("INSERT INTO t VALUES (3, 3)", true).should contain("UNIQUE constraint failed")
  end

  # The trigger puts the parent back, so every row has its parent at the end; a
  # RESTRICT key refuses the DELETE all the same.
  it "lets a RESTRICT key refuse at once" do
    ["RESTRICT", "NO ACTION"].each do |action|
      list = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d)", "CREATE TABLE c(x REFERENCES t(id) ON DELETE #{action}, y)", "INSERT INTO t VALUES (2, 2, NULL)", "INSERT INTO c VALUES (2, 5)",
              "CREATE TRIGGER r0 AFTER DELETE ON t BEGIN INSERT INTO t VALUES (old.id, 3, NULL); END", "DELETE FROM t"]
      OwnResult.again(list, 6, 6, by: OwnResult::Judge::C, defers: true).should eq("")
      OwnResult.again(list, 6, 6, by: OwnResult::Judge::C).should eq(action == "RESTRICT" ? OwnResult::REFUSED : "")
      OwnResult.wrong_refusals(list).should be_empty
    end
  end

  # Whether the engine makes the difference depends on the tested commit; the name
  # must stand for that form and rows only.
  it "names the differences the engine makes on purpose by their form" do
    by_type = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT COLLATE NOCASE UNIQUE, d TEXT REFERENCES t(a))", "INSERT INTO t VALUES (1, 'A', 'a')"]
    accepted = OwnResult.again(by_type, 2, 2, by: OwnResult::Judge::Engine).empty?
    OwnResult.intended_differences(by_type).should eq(accepted ? {2_u32 => OwnResult::OWN_PARENT_BY_TYPE} : {} of UInt32 => String)
    moved = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d)", "CREATE TABLE c(x REFERENCES t(a) ON UPDATE CASCADE)", "INSERT INTO t VALUES (1, 10, NULL)", "INSERT INTO c VALUES (10)",
             "CREATE TRIGGER r0 BEFORE UPDATE ON t WHEN old.a = 10 BEGIN UPDATE t SET a = 11; END", "PRAGMA foreign_keys = ON", "UPDATE t SET a = 20"]
    follows = OwnResult.again(moved, 6, 6, by: OwnResult::Judge::Engine).empty?
    OwnResult.intended_differences(moved).should eq(follows ? {6_u32 => OwnResult::KEY_IT_HAS_NOW} : {} of UInt32 => String)
    taken = [moved[0], "CREATE TABLE c(x REFERENCES t(a))", moved[2], "INSERT INTO c VALUES (11)"] + moved[4..]
    refuses = OwnResult.again(taken, 6, 6, by: OwnResult::Judge::Engine) == OwnResult::REFUSED
    OwnResult.intended_differences(taken).should eq(refuses ? {6_u32 => OwnResult::PARENT_TAKEN_BACK} : {} of UInt32 => String)
    # Neither a plain missing parent nor a trigger on another column has a name.
    OwnResult.intended_differences(by_type[0..1] + ["INSERT INTO t VALUES (1, 'A', 'b')"]).should be_empty
    OwnResult.key_changes_type?(["CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT UNIQUE, d TEXT REFERENCES t(a))"]).should be_false
    OwnResult.key_changes_type?(["CREATE TABLE t(id, a UNIQUE, d INTEGER REFERENCES t(a))"]).should be_true
    OwnResult.moves_a_key_first?(["CREATE TRIGGER r0 AFTER UPDATE ON t BEGIN UPDATE t SET a = 1; END"], "UPDATE t SET a = 2").should be_false
  end

  it "names a trigger that stops the key's own action, and calls the row an orphan" do
    ignored = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d)", "CREATE TABLE c(x REFERENCES t(id) ON DELETE SET NULL, y)", "INSERT INTO t VALUES (2, 2, NULL)", "INSERT INTO c VALUES (2, 5)",
               "CREATE TRIGGER r0 BEFORE UPDATE ON c BEGIN SELECT RAISE(IGNORE); END", "DELETE FROM t"]
    OwnResult.again(ignored, 6, 6, by: OwnResult::Judge::C, defers: true).should eq("c|1|t|0")
    should_name(ignored, OwnResult::IGNORED)
  end

  it "lets a deferred key wait for COMMIT" do
    tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)", "CREATE TABLE c(x REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED, y)"]
    OwnResult.fault(tables + ["BEGIN", "INSERT INTO c VALUES (5, 1)", "INSERT INTO t VALUES (5, 5, 5)", "COMMIT"]).should be_nil
  end

  it "gives #421's name only to a REPLACE on a table that names itself with SET NULL" do
    tables = ["CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE ON CONFLICT REPLACE, d REFERENCES t(a) ON DELETE SET NULL)"]
    OwnResult.replace_form(tables, "UPDATE OR REPLACE t SET a = 1").should eq("REPLACE in the statement")
    OwnResult.replace_form(tables, "INSERT INTO t VALUES (1, 1, 1)").should eq("REPLACE by a column's clause")
    OwnResult.replace_form(tables, "UPDATE OR IGNORE t SET a = 1").should be_nil
    OwnResult.replace_form(tables, "DELETE FROM t").should be_nil
    OwnResult.replace_form(tables + ["CREATE TRIGGER r AFTER DELETE ON c BEGIN INSERT OR REPLACE INTO t VALUES (1, 1, 1); END"], "DELETE FROM c").should eq("REPLACE in a trigger")
    OwnResult.replace_form(["CREATE TABLE t(id, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)"], "UPDATE t SET a = 1").should be_nil
    OwnResult.replace_form(["CREATE TABLE t(id, a UNIQUE, d REFERENCES t(a) ON DELETE CASCADE)"], "REPLACE INTO t VALUES (1, 1, 1)").should be_nil
  end

  it "judges a transaction with deferred keys by the rows at COMMIT" do
    tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE, d REFERENCES t(a))", "CREATE TABLE c(x REFERENCES t(b) DEFERRABLE INITIALLY DEFERRED, y)", "INSERT INTO t VALUES (1, 1, 1, NULL)"]
    [["BEGIN", "INSERT INTO c VALUES (5, 1)", "COMMIT", "ROLLBACK"],
     ["BEGIN", "INSERT INTO c VALUES (5, 1)", "UPDATE t SET b = 5", "COMMIT"],
     ["BEGIN", "SAVEPOINT s", "INSERT INTO c VALUES (5, 1)", "ROLLBACK TO s", "RELEASE s", "COMMIT"],
     ["BEGIN", "UPDATE t SET d = 7", "COMMIT"],
     ["BEGIN", "PRAGMA defer_foreign_keys = ON", "UPDATE t SET d = 7", "UPDATE t SET a = 7", "COMMIT", "UPDATE t SET d = 8"],
     ["BEGIN", "PRAGMA defer_foreign_keys = ON", "UPDATE t SET d = 7", "UPDATE t SET d = 1", "PRAGMA defer_foreign_keys = OFF", "UPDATE t SET d = 8", "COMMIT"],
    ].each { |transaction| SelfReferences.fault(tables + transaction).should be_nil }
  end

  it "reads the keys of every kind of t, and agrees with the number of rows REPLACE leaves" do
    ["", " WITHOUT ROWID"].each do |suffix|
      OwnResult.fault(["CREATE TABLE t(id INTEGER, a UNIQUE, b, d, PRIMARY KEY(id, a))#{suffix}", "CREATE UNIQUE INDEX sum_bd ON t(b + d)", "CREATE UNIQUE INDEX pair ON t(b, d DESC) WHERE d > 2",
                       "INSERT INTO t VALUES (1, 1, 1, 1), (1, 2, 1, 2), (2, 3, NULL, 3), (3, 4, NULL, 3)", "REPLACE INTO t(id, a, b, d) VALUES (9, 1, 1, 2)", "UPDATE t SET b = NULL"]).should be_nil
    end
  end
end

describe ReplaceGate do
  it "puts a difference patched C does not have down to #382" do
    causes(answer(difference: "error"), answer).should eq(["#382"])
    causes(answer(["CStoredADuplicate"]), answer).should eq(["#382"])
  end

  it "keeps the other issues apart and asks patched C nothing about them" do
    ReplaceGate.causes(answer(["total_changes", "CKeptAnOrphan"]), -> { raise "asked" }) { raise "asked" }.should eq(["#376", ReplaceGate::OTHER_ISSUES["CKeptAnOrphan"]])
    causes(answer(difference: "error"), answer(["CKeptAnOrphan"])).should eq(["#{ReplaceGate::OTHER_ISSUES["CKeptAnOrphan"]}, named with patched C alone"])
    causes(answer(["total_changes", "CStoredADuplicate"]), answer(["total_changes"])).should eq(["#376", "#382"])
    causes(answer(difference: "error"), answer(["total_changes"])).should eq(["#376, named with patched C alone", "#382"])
  end

  it "does not explain a difference patched C still has" do
    causes(answer(difference: "error"), answer(difference: "error")).should be_nil
    causes(answer(["CStoredADuplicate"]), answer(["CStoredADuplicate"])).should be_nil
  end

  it "does not explain a difference that leaves Grant a damaged file" do
    causes(answer(["CStoredADuplicate"]), answer, "row 1 missing from index").should be_nil
  end

  it "finds the damage in a file, and no fault in a row without its parent" do
    ReplaceDifferential.with_pair do |pair|
      ["CREATE TABLE t(id INTEGER PRIMARY KEY, d REFERENCES t(id))", "INSERT INTO t VALUES (1, 7)"].each { |sql| pair.c_step(sql) }
      ReplaceGate.fault_of_file(pair.c_path).should be_nil
      # Script 2A of #382: pinned C stores two rows with a = 7.
      ["PRAGMA recursive_triggers = ON", "CREATE TABLE u(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE ON CONFLICT REPLACE)",
       "CREATE TRIGGER d AFTER DELETE ON u BEGIN INSERT INTO u VALUES (50, 7, 99); END",
       "INSERT INTO u VALUES (1, 1, 1)", "INSERT INTO u VALUES (2, 7, 1)"].each { |sql| pair.c_step(sql) }
      ReplaceGate.fault_of_file(pair.c_path).should eq("non-unique entry in index sqlite_autoindex_u_1")
    end
  end

  # Pinned C refuses the last UPDATE (#382), and the row it moves replaces its
  # own parent (#422).
  orphan = ["PRAGMA foreign_keys = ON", "CREATE TABLE log(x)",
            "CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, a UNIQUE ON CONFLICT REPLACE, d REFERENCES t(a) ON DELETE SET NULL)",
            "INSERT INTO t VALUES (1, 1, NULL), (2, 2, NULL)", "UPDATE t SET d = 2 WHERE id = 1", "UPDATE t SET id = 2 WHERE id = 1"]

  it "tells a row without its parent that patched C has too from any other" do
    ReplaceGate.fault_of_engine(orphan).should eq(stores?(orphan) ? ReplaceGate::ORPHAN_IN_BOTH : nil)
    causes(answer(["CRefusedAValidUpdate"]), answer, ReplaceGate::ORPHAN_IN_BOTH).should eq([ReplaceGate::ORPHAN_IN_BOTH, "#382"])
    causes(answer(["CRefusedAValidUpdate"]), answer(difference: "rows"), ReplaceGate::ORPHAN_IN_BOTH).should be_nil
    causes(answer(["CRefusedAValidUpdate"]), answer, "after UPDATE: foreign key violations").should be_nil
  end

  # #421's skip in t's own key hides the missing parent of a row of c.
  it "knows the same cause when the row without its parent is in c" do
    workload = ReplaceWorkload.of_kind("mixed", 354645_u64)
    ReplaceGate.fault_of_engine(workload).should eq(stores?(workload) ? ReplaceGate::ORPHAN_IN_BOTH : nil)
  end

  it "lets a row stand without its parent when foreign_keys is OFF" do
    ReplaceGate.fault_of_engine(["PRAGMA foreign_keys = OFF"] + orphan[1..]).should be_nil
  end

  it "judges rows that refer to themselves without C's foreign keys" do
    ["UPDATE t SET b = 7 WHERE id = 2", "UPDATE t SET d = 9 WHERE id = 2", "INSERT INTO t VALUES (3, 3, 3, 3)"].each do |write|
      SelfReferences.fault(own_copy[0, 4] + [write]).should be_nil
    end
    ["selfrefs", "deferred", "actions", "differences", "orphans", "rebuild"].each { |kind| SelfReferences.of_kind(kind, 1_u64).should eq(SelfReferences.of_kind(kind, 1_u64)) }
  end

  it "names an index C damaged in both builds" do
    causes(answer(["CDamagedAnIndex"]), answer(["CDamagedAnIndex"])).should eq(["#382, C damaged an index"])
  end

  it "exits 0 on a real workload of #382 and names its seed" do
    code, output = run_gate("1", "20262405", ENV["PATCHED"])
    output.should contain("#382: 1 workloads, seeds 20262405")
    code.should eq(0)
  end

  it "exits 1 when the patched program still differs" do
    code, output = run_gate("1", "20262405", ENV["GATE"])
    output.should contain("NOT EXPLAINED seed 20262405")
    code.should eq(1)
  end

  it "fails when the patched program gives no result, a broken one, or an error" do
    ["#!/bin/sh\nexit 0\n", "#!/bin/sh\necho '{'\n", "#!/bin/sh\nexit 3\n"].each do |text|
      with_program(text) do |path|
        code, output = run_gate("1", "20262405", path)
        code.should_not eq(0)
        output.should contain("seed 20262405")
      end
    end
    run_gate("1", "20262405", "/nonexistent").first.should_not eq(0)
  end

  it "refuses an empty run" do
    run_gate("0", "1", ENV["PATCHED"]).first.should_not eq(0)
    run_gate("5").first.should_not eq(0)
  end
end
