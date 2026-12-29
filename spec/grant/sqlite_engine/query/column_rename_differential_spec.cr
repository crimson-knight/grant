require "spec"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/column_rename_walk"
require "../../../support/sqlite_engine/reference_library"

# ALTER TABLE ... RENAME COLUMN over every place of a stored statement that can
# hold a column's name (parse.y; alter.c, renameColumnFunc): Grant's engine
# stores what C SQLite 3.51.0 stores, refuses what it refuses with its message,
# and afterwards the views and triggers give the same rows. The cases are in
# column_rename_cases.txt. The two lists below hold the cases Grant answers in
# another way.
module ColumnRenameForms
  record Form, name : String, list_of_statements : Array(String), rename : String

  # What one engine did with a form: the *step* that failed and its *error*, the
  # statements it stored, and the rows read after the writes of `PROBES`.
  record Outcome, step : String, error : String?, list_of_texts : Array(String), list_of_rows : Array(String)

  alias Run = ColumnRenameWalk::Run
  alias Failure = ColumnRenameWalk::Failure

  DEFAULT_RENAME = "ALTER TABLE t RENAME COLUMN email TO mail"
  PROBES         = ["INSERT INTO log VALUES ('a', 'q')", "INSERT INTO log VALUES ('new', 'q')", "INSERT INTO t VALUES (7, 'n', 'a')",
                    "UPDATE t SET kind = kind || '1' WHERE id > 1", "UPDATE o SET v = v || '1'", "DELETE FROM t WHERE id = 7"]
  STORED = "SELECT sql FROM (SELECT 0 AS place, rowid AS entry, sql FROM sqlite_schema UNION ALL " \
           "SELECT 1, rowid, sql FROM sqlite_temp_schema) WHERE sql IS NOT NULL ORDER BY place, entry"
  READABLE = "SELECT name FROM (SELECT name, type FROM sqlite_schema UNION ALL SELECT name, type FROM sqlite_temp_schema) " \
             "WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite%' ORDER BY name"

  # What Grant answers when a name means something else after the rename.
  private def self.another_meaning(place : String, old : String = "email", new : String = "mail") : String
    "unsupported SQL: RENAME COLUMN #{old} TO #{new}, which changes what a name means in #{place}"
  end

  private def self.not_resolved(byte : UInt32, place : String) : String
    "unsupported SQL: RENAME COLUMN email, named at byte #{byte} where Grant's engine does not resolve it, in #{place}"
  end

  # Forms Grant refuses with this message. Each keeps the catalog as it was.
  REFUSED = {
    # C renames, and a name silently means another column or a text from then on.
    "view-on-view-dq"           => another_meaning("view w"),
    "view-on-view-order"        => another_meaning("view w"),
    "view-natural"              => another_meaning("view v"),
    "view-natural-other-shared" => another_meaning("view v"),
    "view-natural-gain"         => another_meaning("view v"),
    "view-natural-star"         => another_meaning("view v"),
    "view-capture-inner"        => another_meaning("view v"),
    "view-dup-columns"          => another_meaning("view w"),
    "using-three"               => another_meaning("view v"),
    "span"                      => another_meaning("view w"),
    "swallowed-order"           => another_meaning("view v"),
    "swallowed-order-compound"  => another_meaning("view v"),
    "update-of-view"            => another_meaning("trigger x"),
    "table-check-true"          => another_meaning("table c", new: "true"),
    "rowid-name-becomes"        => another_meaning("view v", old: "kind", new: "rowid"),
    "rowid-taken"               => another_meaning("view v", old: "a", new: "rowid"),
    # C renames and leaves a trigger that fails when it fires.
    "instead-insert" => "error in trigger x after rename: table v has no column named email",
    "broken-trigger" => "error in trigger x: table o has no column named gone",
    # Grant's engine never compiles the place.
    "view-with-unused"              => not_resolved(35, "view v"),
    "trigger-unused-with"           => not_resolved(79, "trigger x"),
    "set-same-twice"                => not_resolved(72, "trigger x"),
    "up-set-same-twice"             => not_resolved(129, "trigger x"),
    "view-recursive-order-star"     => not_resolved(125, "view v"),
    "view-recursive-order-star-own" => not_resolved(119, "view v"),
    # A TEMP table has the renamed table's name.
    "temp-table-same-name"               => "unsupported SQL: RENAME COLUMN email, while temp.t has the table's name, in view v",
    "temp-table-same-name-trigger-reads" => "unsupported SQL: RENAME COLUMN email, while temp.t has the table's name, in trigger x",
    # Grant's engine cannot run the statement.
    "view-agg-order"       => "unsupported SQL: ORDER BY inside aggregate group_concat() in view v",
    "view-window"          => "unsupported SQL: window function sum() in view v",
    "view-window-named"    => "unsupported SQL: WINDOW clause in view v",
    "view-window-unused"   => "unsupported SQL: WINDOW clause in view v",
    "view-nested-join"     => "unsupported SQL: parenthesized join in FROM in view v",
    "view-right-join"      => "unsupported SQL: RIGHT JOIN in view v",
    "update-row-select"    => "unsupported SQL: row-value subquery in a SET clause in trigger x",
    "up-target-expr-index" => "error in trigger x: ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint",
    "rowid-upsert"         => "error in trigger x: ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint",
  }

  # Forms Grant renames where C refuses or keeps the old name, with the one
  # statement that differs.
  RENAMED = {
    "up-two-clauses"  => "CREATE TRIGGER x AFTER INSERT ON log BEGIN INSERT INTO t(mail, kind) VALUES (NEW.v, 'a') ON CONFLICT(id) DO NOTHING ON CONFLICT(mail) DO UPDATE SET mail = excluded.mail WHERE t.mail <> 'z'; END",
    "update-from-on"  => "CREATE TRIGGER x AFTER INSERT ON log BEGIN UPDATE log SET v = o.v FROM o JOIN t ON t.mail = o.email WHERE log.v = o.email; END",
    "view-order-star" => "CREATE VIEW v AS SELECT * FROM t ORDER BY mail",
  }

  LINES  = {{ read_file("#{__DIR__}/../../../support/sqlite_engine/column_rename_cases.txt") }}.lines
  TABLES = LINES.skip_while { |line| line != "## tables" }.skip(1).take_while { |line| !line.starts_with?('#') }

  def self.forms : Array(Form)
    groups = [] of Array(String)
    LINES.skip_while { |line| line != "## tables" }.skip(TABLES.size + 1).each do |line|
      line.starts_with?("# ") ? groups << [line.lchop("# ")] : groups.last << line
    end
    groups.map do |lines|
      statements = lines.skip(1)
      rename = statements.last.starts_with?("ALTER") ? statements.pop : DEFAULT_RENAME
      Form.new(lines.first, statements, rename)
    end
  end

  # Stores the form, renames, and reads every table and view after `PROBES`.
  def self.outcome(form : Form, run : Run) : Outcome
    (TABLES + form.list_of_statements).each do |sql|
      answer = run.call(sql)
      return Outcome.new("store", answer.message, [] of String, [] of String) if answer.is_a?(Failure)
    end
    before = texts(run)
    answer = run.call(form.rename)
    return Outcome.new("rename", answer.message, before == texts(run) ? [] of String : ["the catalog changed"], [] of String) if answer.is_a?(Failure)
    probed = PROBES.map { |sql| (failed = run.call(sql)).is_a?(Failure) ? "#{sql}: #{failed.message}" : sql }
    names = run.call(READABLE)
    raise names.message if names.is_a?(Failure)
    rows = names.map do |name|
      table = name[/"(.*)"/, 1]
      "#{table}: #{(read = run.call(%(SELECT * FROM "#{table}"))).is_a?(Failure) ? read.message : read}"
    end
    Outcome.new("done", nil, texts(run), probed + rows)
  end

  private def self.texts(run : Run) : Array(String)
    answer = run.call(STORED)
    raise answer.message if answer.is_a?(Failure)
    answer
  end
end

describe "ALTER TABLE ... RENAME COLUMN beside C SQLite" do
  ColumnRenameForms.forms.each do |form|
    if message = ColumnRenameForms::REFUSED[form.name]?
      it "refuses #{form.name} and keeps the catalog" do
        ColumnRenameWalk.in_grant { |run| ColumnRenameForms.outcome(form, run) }.should eq(ColumnRenameForms::Outcome.new("rename", message, [] of String, [] of String))
      end
    elsif text = ColumnRenameForms::RENAMED[form.name]?
      it "renames #{form.name}" do
        outcome = ColumnRenameWalk.in_grant { |run| ColumnRenameForms.outcome(form, run) }
        outcome.error.should be_nil
        outcome.list_of_texts.should contain([text].inspect)
      end
    elsif SQLiteEngineReferenceLibrary.linked?
      it "answers #{form.name} as C does" do
        expected = ColumnRenameWalk.in_c { |run| ColumnRenameForms.outcome(form, run) }
        ColumnRenameWalk.in_grant { |run| ColumnRenameForms.outcome(form, run) }.should eq(expected)
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("renaming the column of #{form.name}")
    end
  end

  if SQLiteEngineReferenceLibrary.linked?
    it "stores what C stores, there and back, in every case of the walk" do
      differences = {} of String => String
      ColumnRenameWalk.each_case do |facts|
        next unless facts.place.as_in_c
        expected = ColumnRenameWalk.in_c { |run| facts.answer(&run) }
        answer = ColumnRenameWalk.in_grant { |run| facts.answer(&run) }
        differences[facts.place.name] ||= "#{facts.list_of_statements.last}\nC: #{expected}\nGrant: #{answer}" unless answer.in_any_order == expected.in_any_order
      end
      fail differences.values.join("\n\n") unless differences.empty?
    end
  else
    pending SQLiteEngineReferenceLibrary.pending_reason("every case of the rename walk")
  end
end
