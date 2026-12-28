require "spec"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/query_oracle"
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

  # Runs one statement: its rows as text, or the message it failed with.
  alias Run = String -> Array(String) | Failure
  record Failure, message : String

  DEFAULT_RENAME = "ALTER TABLE t RENAME COLUMN email TO mail"
  PROBES         = ["INSERT INTO log VALUES ('a', 'q')", "INSERT INTO log VALUES ('new', 'q')", "INSERT INTO t VALUES (7, 'n', 'a')",
                    "UPDATE t SET kind = kind || '1' WHERE id > 1", "UPDATE o SET v = v || '1'", "DELETE FROM t WHERE id = 7"]
  STORED = "SELECT sql FROM (SELECT 0 AS place, rowid AS entry, sql FROM sqlite_schema UNION ALL " \
           "SELECT 1, rowid, sql FROM sqlite_temp_schema) WHERE sql IS NOT NULL ORDER BY place, entry"
  READABLE = "SELECT name FROM (SELECT name, type FROM sqlite_schema UNION ALL SELECT name, type FROM sqlite_temp_schema) " \
             "WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite%' ORDER BY name"

  # Forms Grant refuses, with the message, where C renames. Each keeps the
  # catalog as it was.
  REFUSED = {} of String => String

  # Forms Grant renames where C refuses or keeps the old name, with the one
  # statement that differs.
  RENAMED = {} of String => String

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

  def self.in_c(form : Form) : Outcome
    connection = SQLiteQueryOracle::Connection.new(":memory:")
    outcome(form) do |sql|
      answer = connection.query(sql)
      (message = answer.error) ? Failure.new(message) : answer.list_of_rows.map(&.inspect)
    end
  ensure
    connection.try(&.close)
  end

  def self.in_grant(form : Form) : Outcome
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    outcome(form) do |sql|
      rows = [] of String
      query = session.prepare(sql)
      while query.step
        rows << query.row.inspect
      end
      rows
    rescue error : Grant::SQLiteEngine::Error
      Failure.new(error.message || "")
    end
  ensure
    session.try(&.database.close)
  end

  # Stores the form, renames, and reads every table and view after `PROBES`.
  private def self.outcome(form : Form, &run : String -> Array(String) | Failure) : Outcome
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

  private def self.texts(run : String -> Array(String) | Failure) : Array(String)
    answer = run.call(STORED)
    raise answer.message if answer.is_a?(Failure)
    answer
  end
end

describe "ALTER TABLE ... RENAME COLUMN beside C SQLite" do
  ColumnRenameForms.forms.each do |form|
    if message = ColumnRenameForms::REFUSED[form.name]?
      it "refuses #{form.name} and keeps the catalog" do
        ColumnRenameForms.in_grant(form).should eq(ColumnRenameForms::Outcome.new("rename", message, [] of String, [] of String))
      end
    elsif text = ColumnRenameForms::RENAMED[form.name]?
      it "renames #{form.name}" do
        outcome = ColumnRenameForms.in_grant(form)
        outcome.error.should be_nil
        outcome.list_of_texts.should contain([text].inspect)
      end
    elsif SQLiteEngineReferenceLibrary.linked?
      it "answers #{form.name} as C does" do
        ColumnRenameForms.in_grant(form).should eq(ColumnRenameForms.in_c(form))
      end
    else
      pending SQLiteEngineReferenceLibrary.pending_reason("renaming the column of #{form.name}")
    end
  end
end
