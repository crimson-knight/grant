require "spec"
require "../../../../src/grant/sqlite_engine"
require "../../../support/sqlite_engine/column_rename_walk"

private module TableChangeRules
  alias Edit = Grant::SQLiteEngine::Query::SchemaEdit
  alias Place = Edit::Place
  alias Run = ColumnRenameWalk::Run
  alias Failure = ColumnRenameWalk::Failure

  # The oracle lists the places edited in each mode, independently of the
  # resolver. The source itself can have an alias even when its qualifier stays.
  MODES = {
    {false, false} => Place.values,
    {false, true}  => Place.values,
    {true, false}  => [Place::Owner],
    {true, true}   => [Place::Owner, Place::Parent],
  }

  STORED = "SELECT name, tbl_name, sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY rowid"
  RENAME = "ALTER TABLE p RENAME TO r"
  DROP   = "ALTER TABLE t DROP COLUMN email"
  BASE   = ["CREATE TABLE p(b)", "CREATE TABLE q(b)", "INSERT INTO p VALUES ('one')", "INSERT INTO q VALUES ('two')"]

  # One move on a fresh database, observed before, after and after rollback.
  # A failure in the fixture itself is never an expected refusal of the move.
  def self.trace(run : Run, setup : Array(String), move : String, reads : Array(String)) : Array(String)
    run.call("PRAGMA legacy_alter_table=OFF").should eq([] of String)
    setup.each do |sql|
      result = run.call(sql)
      raise "#{sql}: #{result.message}" if result.is_a?(Failure)
    end
    probes = [STORED] + reads
    (probes + ["BEGIN", move] + probes + ["ROLLBACK"] + probes).map do |sql|
      result = run.call(sql)
      result.is_a?(Failure) ? "error: #{result.message}" : result.inspect
    end
  end

  def self.compare(setup : Array(String), move : String, reads : Array(String), refused : Bool = false) : String
    raise "table change walk exceeded 2 GB" if GC.stats.heap_size > 2_000_000_000_u64
    expected = ColumnRenameWalk.in_c { |run| trace(run, setup, move, reads) }
    given = ColumnRenameWalk.in_grant { |run| trace(run, setup, move, reads) }
    if given != expected
      fail "#{setup} #{move}\nC: #{expected}\nGrant: #{given}"
    end
    before = reads.size.to_u32 + 1_u32
    expected[before + 1_u32].starts_with?("error: ").should eq(refused), "#{setup} #{move}: #{expected}"
    expected.first(before).should eq(expected.last(before))
    given[before + 1_u32]
  end

  # Before 3.55 renameTableTest restores DQS before preparing a view. In 3.55
  # it restores DQS afterward. Compare each release to its literal answer,
  # including the rows that distinguish a column from the fallback text.
  def self.quoted_drop(run : Run, setup : Array(String), expression : String) : Nil
    older = run.call("SELECT sqlite_version() < '3.55'")
    strict = case older
             when ["[1]"] then false
             when ["[0]"] then true
             else              raise "unknown view drop rules for #{older}"
             end
    view = setup.last.starts_with?("CREATE VIEW")
    run.call("PRAGMA legacy_alter_table=OFF").should eq([] of String)
    setup.each { |sql| run.call(sql).should eq([] of String) }
    run.call("INSERT INTO t VALUES(1, 'a', 'sms'), (2, 'b', 'email')").should eq([] of String)
    schema = "SELECT sql FROM sqlite_schema ORDER BY rowid"
    original = setup.map { |sql| [sql].inspect }
    read = view ? "SELECT * FROM v" : "SELECT * FROM t"
    rows = view ? ["[1]", "[2]"] : [%([1, "a", "sms"]), %([2, "b", "email"])]
    run.call(schema).should eq(original)
    run.call(read).should eq(rows)
    run.call("BEGIN").should eq([] of String)
    if view && !strict && !expression.includes?("IS NOT NULL")
      run.call(DROP).should eq([] of String)
      run.call(schema).should eq([["CREATE TABLE t(id, channel)"].inspect, [setup.last].inspect])
      run.call(read).should eq(["[1]"])
    else
      run.call(DROP).should eq(quoted_failure(run, setup.last, expression, strict))
      run.call(schema).should eq(original)
      run.call(read).should eq(rows)
    end
    run.call("ROLLBACK").should eq([] of String)
    run.call(schema).should eq(original)
    run.call(read).should eq(rows)
  end

  # SQLite 3.45 reports just the column name. The 3.51 and 3.55 builds
  # add a hint when the missing reference itself is double-quoted.
  private def self.quoted_failure(run : Run, sql : String, expression : String, strict : Bool) : Failure
    view = sql.starts_with?("CREATE VIEW")
    label = view ? "view v" : (sql.starts_with?("CREATE INDEX") ? "index i" : "table t")
    quoted = view ? strict && expression.starts_with?("channel") : !expression.includes?("IS NOT NULL")
    hint = quoted && run.call("SELECT sqlite_version() LIKE '3.45.%'") == ["[0]"]
    column = hint ? %("email" - should this be a string literal in single-quotes?) : "email"
    Failure.new("error in #{label} after drop column: no such column: #{column}")
  end

  # A finite product. Every case uses a new pair of databases.
  class Budget
    getter steps = 0_u16

    # Bounds each group of independent transitions.
    def advance : Nil
      raise "table change walk exceeded 512 cases" if @steps >= 512_u16
      @steps += 1_u16
    end
  end
end

describe "ALTER TABLE name resolution" do
  # collar: none, the inputs form a finite set of bindings and modes
  describe ".renames?" do
    it "changes only bound table names in the active mode" do
      count = 0_u8
      TableChangeRules::MODES.each do |(legacy, keys), places|
        TableChangeRules::Place.values.each do |place|
          {false, true}.each do |own|
            {false, true}.each do |aliased|
              expected = own && places.includes?(place) && !(aliased && place == TableChangeRules::Place::Qualifier)
              given = TableChangeRules::Edit.renames?(place, own, aliased, legacy, keys)
              given.should eq(expected), "changes only bound table names: #{place}, own #{own}, alias #{aliased}, legacy #{legacy}, keys #{keys}"
              count += 1_u8
            end
          end
        end
      end
      count.should eq(80_u8)
    end
  end

  # collar: none, a source resolves to a table, a subquery or a CTE
  describe "#from_entry" do
    it "keeps aliases local in FROM, JOIN, comma lists, subqueries and CTEs" do
      budget = TableChangeRules::Budget.new
      {"OFF", "ON"}.each do |legacy|
        setup = TableChangeRules::BASE + ["PRAGMA legacy_alter_table=#{legacy}"]
        {"", "main."}.each do |schema|
          {"p", "P", "r", "other"}.each do |alias_name|
            {
              "SELECT #{alias_name}.b FROM #{schema}q AS #{alias_name}",
              "SELECT #{alias_name}.b FROM #{schema}p AS #{alias_name}",
              "SELECT #{alias_name}.b FROM #{schema}q AS #{alias_name} JOIN #{schema}p AS actual",
              "SELECT #{alias_name}.b FROM #{schema}q AS #{alias_name}, #{schema}p AS actual",
              "SELECT (SELECT #{alias_name}.b FROM #{schema}q AS #{alias_name}) FROM #{schema}p",
              "SELECT (SELECT #{alias_name}.b) FROM #{schema}q AS #{alias_name}",
              "WITH p AS (SELECT b FROM #{schema}q) SELECT #{alias_name}.b FROM p AS #{alias_name}",
            }.each do |query|
              budget.advance
              TableChangeRules.compare(setup + ["CREATE VIEW v AS #{query}"], TableChangeRules::RENAME, ["SELECT * FROM v"])
            end
          end
        end
      end
      budget.steps.should eq(112_u16)
    end
  end

  # collar: none, a qualifier names an alias or a table
  describe "#bound_qualifier" do
    it "follows a real qualifier, rowid and star and refuses a name captured after rename" do
      {"p.b", "P.rowid", "p.*", "main.p.b"}.each do |term|
        TableChangeRules.compare(TableChangeRules::BASE + ["CREATE VIEW v AS SELECT #{term} FROM main.p"],
          TableChangeRules::RENAME, ["SELECT * FROM v"])
      end
      TableChangeRules.compare(TableChangeRules::BASE + ["CREATE VIEW v AS SELECT p.b FROM p JOIN q AS r"],
        TableChangeRules::RENAME, ["SELECT * FROM v"], refused: true).should eq("error: error in view v after rename: ambiguous column name: r.b")
    end
  end

  # collar: none, a schema is fixed by the object or chosen by search order
  describe "#fixed_schema" do
    it "distinguishes schema owners, REFERENCES, INTO, UPDATE and trigger aliases" do
      budget = TableChangeRules::Budget.new
      {"OFF", "ON"}.each do |legacy|
        {"OFF", "ON"}.each do |keys|
          setup = TableChangeRules::BASE + ["PRAGMA legacy_alter_table=#{legacy}", "PRAGMA foreign_keys=#{keys}"]
          {
            "CREATE TABLE child(v REFERENCES p(b))",
            "CREATE TRIGGER x AFTER INSERT ON p BEGIN INSERT INTO q VALUES(new.b); END",
            "CREATE TRIGGER x AFTER UPDATE ON q BEGIN INSERT INTO p VALUES(new.b); END",
            "CREATE TRIGGER x AFTER UPDATE ON q BEGIN UPDATE p SET b=new.b WHERE p.b=old.b; END",
            "CREATE TRIGGER x AFTER INSERT ON q BEGIN INSERT INTO p SELECT p.b FROM q AS p; END",
            "CREATE INDEX i ON p(b) WHERE p.b IS NOT NULL",
          }.each do |sql|
            budget.advance
            TableChangeRules.compare(setup + [sql], TableChangeRules::RENAME, ["SELECT * FROM q"],
              refused: legacy == "ON" && sql.starts_with?("CREATE INDEX"))
          end
          budget.advance
          TableChangeRules.compare(["PRAGMA legacy_alter_table=#{legacy}", "CREATE TABLE p(b CHECK(p.b > 0))"],
            TableChangeRules::RENAME, ["SELECT * FROM p"], refused: legacy == "ON")
          {"", "main.", "temp.", "aux."}.each do |prefix|
            budget.advance
            sql = "CREATE TEMP TRIGGER x AFTER INSERT ON #{prefix}p BEGIN SELECT new.b; END"
            TableChangeRules.compare(setup + ["ATTACH ':memory:' AS aux", "CREATE TABLE aux.p(b)", "CREATE TEMP TABLE p(b)", sql],
              "ALTER TABLE main.p RENAME TO r", ["SELECT tbl_name, sql FROM sqlite_temp_schema WHERE name='x'", "SELECT * FROM temp.p"])
          end
        end
      end
      budget.steps.should eq(44_u16)
    end
  end

  # collar: none, a name either bound before the drop or fell back to text
  describe "#literal" do
    table = "CREATE TABLE t(id, email, channel"
    {"'email'", %("email"), "email", "[email]", "`email`", %("absent")}.each do |term|
      {"channel <> #{term}", "channel <> #{term} AND email IS NOT NULL", "email IS NOT NULL AND channel <> #{term}"}.each do |expr|
        {
          [table + ", CHECK(#{expr}))"],
          [table + " CHECK(#{expr}))"],
          [table + ")", "CREATE INDEX i ON t(channel) WHERE #{expr}"],
          [table + ")", "CREATE INDEX i ON t((#{expr}))"],
          [table + ")", "CREATE VIEW v AS SELECT id FROM t WHERE #{expr}"],
        }.each do |setup|
          it "keeps quoted text and refuses a real column in #{setup.last}" do
            view = setup.last.starts_with?("CREATE VIEW")
            if term == %("email")
              ColumnRenameWalk.in_c { |run| TableChangeRules.quoted_drop(run, setup, expr) }
              ColumnRenameWalk.in_grant { |run| TableChangeRules.quoted_drop(run, setup, expr) }
            else
              reads = ["SELECT * FROM t"]
              reads << "SELECT * FROM v" if view
              refused = expr.includes?("IS NOT NULL") || !term.in?("'email'", %("absent"))
              result = TableChangeRules.compare(setup + ["INSERT INTO t VALUES(1, 'a', 'sms')"], TableChangeRules::DROP, reads, refused)
              result.starts_with?("error: ").should eq(refused)
            end
          end
        end
      end
    end
  end

  # collar: none, the parser sets the input limits and reports incomplete statements
  describe "#rewrite" do
    it "keeps an index name but refuses a whole single-quoted key and a missing column" do
      setup = ["CREATE TABLE t(email, b)", "INSERT INTO t VALUES('x', 'email')"]
      TableChangeRules.compare(setup + ["CREATE INDEX email ON t(b)"], TableChangeRules::DROP, ["SELECT * FROM t"])
      TableChangeRules.compare(setup + ["CREATE INDEX i ON t('email')"], TableChangeRules::DROP, ["SELECT * FROM t"], refused: true)
      TableChangeRules.compare(setup, "ALTER TABLE t DROP COLUMN absent", ["SELECT * FROM t"], refused: true).should eq(%(error: no such column: "absent"))
      TableChangeRules.compare(setup, "ALTER TABLE t RENAME TO", ["SELECT * FROM t"], refused: true)
    end
  end
end
