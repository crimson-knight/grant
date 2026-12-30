require "spec"
require "../../../support/sqlite_engine/replace_differential"

private module TextParentFixture
  alias Value = Grant::SQLiteEngine::Value
  alias Rows = Array(Array(Value))

  PARENT   = "CREATE TABLE p(a TEXT UNIQUE, b)"
  CHILD    = "CREATE TABLE c(x REFERENCES p(a) ON DELETE SET NULL)"
  SIBLING  = "CREATE TABLE d(y INTEGER PRIMARY KEY REFERENCES p(a)) WITHOUT ROWID"
  INSERTS  = ["INSERT INTO p VALUES (4, 1)", "INSERT INTO c VALUES (4)"]
  EMPTY    = [] of Array(Value)
  ORIGINAL = [["4", 1_i64] of Value]
  UPDATED  = [["next", 1_i64] of Value]
  FOUR     = [[4_i64] of Value]
  CLEARED  = [[nil] of Value]
  ORPHAN   = [["c", 1_i64, "p", 0_i64] of Value]
  REFUSAL  = "FOREIGN KEY constraint failed"

  # Checks the query itself so an error cannot stand in for an empty table.
  def self.rows(step : SQLiteWriteOracle::StepResult) : Rows
    step.outcome.error.should be_nil
    step.outcome.list_of_rows
  end

  # The old C scan could miss an integer child unless another index seek
  # converted the TEXT key first. Grant applies parent affinity in either order.
  def self.children_after(setup : Array(String), change : String, parents : Rows,
                          refused : Bool = false, orphan_in_351 : Bool = false, sibling_rows : Rows? = EMPTY) : Rows
    ReplaceDifferential.with_pair do |pair|
      (["PRAGMA foreign_keys = ON"] + setup).each do |sql|
        pair.c_step(sql).outcome.error.should be_nil
        pair.engine_step(sql).outcome.error.should be_nil
      end
      pair.open_row_difference.should be_nil
      version = rows(pair.c_step("SELECT sqlite_version()"))
      (version == [["3.51.0"]] || version == [["3.55.0"]]).should be_true
      orphan = orphan_in_351 && version == [["3.51.0"]]
      reference = pair.c_step(change)
      grant = pair.engine_step(change)
      grant.outcome.error.should eq(refused ? REFUSAL : nil)
      reference.outcome.error.should eq(refused && !orphan ? REFUSAL : nil)

      rows(pair.engine_step("SELECT * FROM p ORDER BY rowid")).should eq(parents)
      rows(pair.engine_step("PRAGMA foreign_key_check")).should be_empty
      rows(pair.c_step("PRAGMA foreign_key_check")).should eq(orphan ? ORPHAN : EMPTY)
      if orphan
        rows(pair.c_step("SELECT * FROM p")).should eq(change == "DELETE FROM p" ? EMPTY : UPDATED)
        rows(pair.c_step("SELECT x FROM c")).should eq(FOUR)
      else
        SQLiteWriteOracle::Pair.difference(reference, grant, true).should be_nil
        pair.open_row_difference.should be_nil
        pair.file_difference.should be_nil
      end
      # A missing sibling is distinct from an empty one.
      if expected = sibling_rows
        rows(pair.c_step("SELECT * FROM d")).should eq(expected)
        rows(pair.engine_step("SELECT * FROM d")).should eq(expected)
      end
      rows(pair.engine_step("SELECT * FROM c ORDER BY rowid"))
    end
  end
end

describe "an integer child of a TEXT parent (#387)" do
  if SQLiteEngineReferenceLibrary.linked?
    parent = TextParentFixture::PARENT
    child = TextParentFixture::CHILD
    sibling = TextParentFixture::SIBLING
    inserts = TextParentFixture::INSERTS
    empty = TextParentFixture::EMPTY
    original = TextParentFixture::ORIGINAL
    updated = TextParentFixture::UPDATED
    four = TextParentFixture::FOUR
    cleared = TextParentFixture::CLEARED
    delete = "DELETE FROM p"
    update = "UPDATE p SET a = 'next'"

    it "SET NULL clears integer 4 when the WITHOUT ROWID sibling is empty" do
      TextParentFixture.children_after([parent, child, sibling] + inserts, delete, empty).should eq(cleared)
    end
    cascade = "CREATE TABLE c(x REFERENCES p(a) ON DELETE CASCADE)"
    it "CASCADE removes integer 4 when the WITHOUT ROWID sibling is empty" do
      TextParentFixture.children_after([parent, cascade, sibling] + inserts, delete, empty).should eq(empty)
    end
    it "SET NULL clears the child with the sibling declared first" do
      TextParentFixture.children_after([parent, sibling, child] + inserts, delete, empty).should eq(cleared)
    end
    it "SET NULL clears the child between two WITHOUT ROWID siblings" do
      setup = [parent, sibling, child, "CREATE TABLE e(z INT PRIMARY KEY REFERENCES p(a)) WITHOUT ROWID"]
      TextParentFixture.children_after(setup + inserts, delete, empty).should eq(cleared)
    end
    it "an occupied sibling refuses DELETE and restores the child" do
      TextParentFixture.children_after([parent, child, sibling] + inserts + ["INSERT INTO d VALUES (4)"],
        delete, original, refused: true, sibling_rows: four).should eq(four)
    end
    it "SET NULL reaches the child with a secondary index on the sibling" do
      TextParentFixture.children_after([parent, child, "CREATE TABLE d(y INT REFERENCES p(a))", "CREATE INDEX dy ON d(y)"] + inserts,
        delete, empty).should eq(cleared)
    end
    {"TEXT", "INT"}.each do |type|
      it "SET NULL clears a #{type} child" do
        TextParentFixture.children_after([parent, "CREATE TABLE c(x #{type} REFERENCES p(a) ON DELETE SET NULL)", sibling] + inserts,
          delete, empty).should eq(cleared)
      end
    end

    {"DELETE" => delete, "UPDATE" => update}.each do |event, change|
      {"RESTRICT", "NO ACTION"}.each do |action|
        rule = "CREATE TABLE c(x REFERENCES p(a) ON #{event} #{action})"
        it "#{action} refuses #{event} and preserves both rows" do
          TextParentFixture.children_after([parent, rule, sibling] + inserts, change, original, refused: true).should eq(four)
        end
        it "#{action} protects the child from #{event} with the sibling first in Grant" do
          TextParentFixture.children_after([parent, sibling, rule] + inserts,
            change, original, refused: true, orphan_in_351: action == "NO ACTION").should eq(four)
        end
      end
      defaults = [parent, "CREATE TABLE c(x DEFAULT 9 REFERENCES p(a) ON #{event} SET DEFAULT)", sibling] + inserts
      change_one = "#{change} WHERE a = '4'"
      other = [["9", 2_i64] of Grant::SQLiteEngine::Value]
      it "#{event} sets default 9 when its parent exists" do
        TextParentFixture.children_after(defaults + ["INSERT INTO p VALUES (9, 2)"],
          change_one, (event == "DELETE" ? empty : updated) + other).should eq([[9_i64] of Grant::SQLiteEngine::Value])
      end
      it "#{event} refuses a missing default parent and restores 4" do
        TextParentFixture.children_after(defaults, change_one, original, refused: true).should eq(four)
      end
    end

    updating = [parent, "CREATE TABLE c(x REFERENCES p(a) ON UPDATE CASCADE)", sibling] + inserts
    it "UPDATE CASCADE copies the new text key" do
      TextParentFixture.children_after(updating, update, updated).should eq([["next"] of Grant::SQLiteEngine::Value])
    end
    it "UPDATE CASCADE copies text 5 with the sibling first" do
      setup = [parent, sibling, "CREATE TABLE c(x REFERENCES p(a) ON UPDATE CASCADE)"] + inserts
      TextParentFixture.children_after(setup, "UPDATE p SET a = 5", [["5", 1_i64] of Grant::SQLiteEngine::Value]).should eq([["5"] of Grant::SQLiteEngine::Value])
    end
    it "UPDATE SET NULL clears the integer child" do
      TextParentFixture.children_after([parent, "CREATE TABLE c(x REFERENCES p(a) ON UPDATE SET NULL)", sibling] + inserts,
        update, updated).should eq(cleared)
    end
    it "updating another parent leaves integer 4 alone" do
      TextParentFixture.children_after(updating + ["INSERT INTO p VALUES (5, 2)"],
        "#{update} WHERE a = '5'", original + [["next", 2_i64] of Grant::SQLiteEngine::Value]).should eq(four)
    end

    composite = [
      "CREATE TABLE p(a TEXT UNIQUE, b TEXT, UNIQUE(b, a))",
      "CREATE TABLE c(x, z, FOREIGN KEY(x, z) REFERENCES p(a, b) ON DELETE CASCADE ON UPDATE CASCADE)",
      sibling,
      "INSERT INTO p VALUES (4, 'one'), (5, 'two')",
      "INSERT INTO c VALUES (4, 'one'), (5, 'two'), (NULL, 'one')",
    ]
    other_parent = [["5", "two"] of Grant::SQLiteEngine::Value]
    untouched = [[5_i64, "two"] of Grant::SQLiteEngine::Value, [nil, "one"] of Grant::SQLiteEngine::Value]
    it "composite DELETE skips a NULL term and the other key" do
      TextParentFixture.children_after(composite, "#{delete} WHERE a = '4'", other_parent).should eq(untouched)
    end
    replacement = [["next", "new"] of Grant::SQLiteEngine::Value]
    it "composite UPDATE follows column names in a reversed index" do
      TextParentFixture.children_after(composite, "#{update}, b = 'new' WHERE a = '4'", replacement + other_parent).should eq(replacement + untouched)
    end

    {
      "a missing sibling"       => [] of String,
      "a rowid sibling"         => ["CREATE TABLE d(y INTEGER PRIMARY KEY REFERENCES p(a))"],
      "another index collation" => ["CREATE TABLE d(y INTEGER PRIMARY KEY COLLATE NOCASE REFERENCES p(a)) WITHOUT ROWID"],
      "a two-term sibling seek" => ["CREATE UNIQUE INDEX ab ON p(a,b)", "CREATE TABLE d(y INT, z INT, PRIMARY KEY(y,z), FOREIGN KEY(y,z) REFERENCES p(a,b)) WITHOUT ROWID"],
    }.each do |layout, list_of_siblings|
      it "SET NULL clears 4 with #{layout} except in C 3.51.0" do
        TextParentFixture.children_after([parent, child] + list_of_siblings + inserts,
          delete, empty, orphan_in_351: true, sibling_rows: list_of_siblings.empty? ? nil : empty).should eq(cleared)
      end
      it "CASCADE deletes 4 with #{layout} except in C 3.51.0" do
        TextParentFixture.children_after([parent, cascade] + list_of_siblings + inserts,
          delete, empty, orphan_in_351: true, sibling_rows: list_of_siblings.empty? ? nil : empty).should eq(empty)
      end
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("an integer child of a TEXT parent (#387)")
  end
end
