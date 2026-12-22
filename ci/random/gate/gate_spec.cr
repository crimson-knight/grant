require "spec"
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

describe OwnResult do
  # The tested commit may have the fault or not; the check must say what
  # foreign_key_check finds in the file.
  it "finds a row without its parent that C stores too, and names the cause" do
    stored = ReplaceDifferential.with_pair do |pair|
      own_copy.each { |sql| ReplaceDifferential.engine_step(pair, sql) }
      !ReplaceGate.checks_of(pair.engine_path)[:violations].empty?
    end
    [own_copy, own_copy[0..-2] + ["BEGIN", own_copy.last, "COMMIT"]].each do |statements|
      OwnResult.fault(statements).try(&.cause).should eq(stored ? OwnResult::OWN_COPY : nil)
      SelfReferences.fault(statements).nil?.should eq(!stored)
    end
  end

  it "finds nothing when foreign_keys is OFF" do
    OwnResult.fault(["PRAGMA foreign_keys = OFF"] + own_copy[1..]).should be_nil
  end

  it "puts a row that REPLACE and ON DELETE SET NULL left alone down to #421 and #422" do
    fault = OwnResult.fault(["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, d REFERENCES t(a) ON DELETE SET NULL)",
                             "INSERT INTO t VALUES (1, 1, NULL), (2, 2, NULL)", "UPDATE t SET d = 2 WHERE id = 1", "UPDATE OR REPLACE t SET id = 2 WHERE id = 1"])
    fault.try(&.cause).should eq(OwnResult::SET_NULL)
  end

  it "lets a deferred key wait for COMMIT" do
    tables = ["PRAGMA foreign_keys = ON", "CREATE TABLE t(id INTEGER PRIMARY KEY, a UNIQUE, b UNIQUE)", "CREATE TABLE c(x REFERENCES t(a) DEFERRABLE INITIALLY DEFERRED, y)"]
    OwnResult.fault(tables + ["BEGIN", "INSERT INTO c VALUES (5, 1)", "INSERT INTO t VALUES (5, 5, 5)", "COMMIT"]).should be_nil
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
    ReplaceGate.causes(answer(["total_changes", "CKeptAnOrphan"]), -> { raise "asked" }) { raise "asked" }.should eq(["#376", "#399"])
    causes(answer(difference: "error"), answer(["CKeptAnOrphan"])).should eq(["#399, named with patched C alone"])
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
    ReplaceGate.fault_of_engine(orphan).should eq(ReplaceGate::ORPHAN_IN_BOTH)
    causes(answer(["CRefusedAValidUpdate"]), answer, ReplaceGate::ORPHAN_IN_BOTH).should eq([ReplaceGate::ORPHAN_IN_BOTH, "#382"])
    causes(answer(["CRefusedAValidUpdate"]), answer(difference: "rows"), ReplaceGate::ORPHAN_IN_BOTH).should be_nil
    causes(answer(["CRefusedAValidUpdate"]), answer, "after UPDATE: foreign key violations").should be_nil
  end

  # #421's skip in t's own key hides the missing parent of a row of c.
  it "knows the same cause when the row without its parent is in c" do
    ReplaceGate.fault_of_engine(ReplaceWorkload.of_kind("mixed", 354645_u64)).should eq(ReplaceGate::ORPHAN_IN_BOTH)
  end

  it "lets a row stand without its parent when foreign_keys is OFF" do
    ReplaceGate.fault_of_engine(["PRAGMA foreign_keys = OFF"] + orphan[1..]).should be_nil
  end

  it "judges rows that refer to themselves without C's foreign keys" do
    ["UPDATE t SET b = 7 WHERE id = 2", "UPDATE t SET d = 9 WHERE id = 2", "INSERT INTO t VALUES (3, 3, 3, 3)"].each do |write|
      SelfReferences.fault(own_copy[0, 4] + [write]).should be_nil
    end
    SelfReferences.statements(1_u64).should eq(SelfReferences.statements(1_u64))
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
