require "../../support/m03_fixture"

# Issue #500: a table that Grant rebuilds on SQLite keeps its triggers.
module SqliteRebuildTriggers
  alias Statements = Grant::Schema::AdapterStatements

  # Every call that rebuilds a table, on the table p of `on_table`, and two
  # that change it in place: add_reference and remove_timestamps.
  CHANGES = {
    "change_column"           => ->(on : Statements) { on.change_column("p", "v", :string, limit: 50) },
    "change_column_default"   => ->(on : Statements) { on.change_column_default("p", "v", to: "x") },
    "change_column_null"      => ->(on : Statements) { on.change_column_null("p", "v", false) },
    "remove_column"           => ->(on : Statements) { on.remove_column("p", "gone") },
    "remove_columns"          => ->(on : Statements) { on.remove_columns("p", "gone") },
    "add_column"              => ->(on : Statements) { on.add_column("p", "made", :string, default_sql: "lower('A')") },
    "add_foreign_key"         => ->(on : Statements) { on.add_foreign_key("p", "q", column: "q_id") },
    "remove_foreign_key"      => ->(on : Statements) { on.remove_foreign_key("p", column: "other_id") },
    "add_check_constraint"    => ->(on : Statements) { on.add_check_constraint("p", "id > 0", name: "positive") },
    "remove_check_constraint" => ->(on : Statements) { on.remove_check_constraint("p", name: "short") },
    "add_unique_constraint"   => ->(on : Statements) { on.add_unique_constraint("p", ["q_id"], name: "one_q") },
    "remove_unique"           => ->(on : Statements) { on.remove_unique_constraint("p", ["gone"]) },
    "add_reference"           => ->(on : Statements) { on.add_reference("p", "r", foreign_key: {to_table: "q"}) },
    "remove_reference"        => ->(on : Statements) { on.remove_reference("p", "other", foreign_key: true) },
    "add_timestamps"          => ->(on : Statements) { on.remove_timestamps("p"); on.add_timestamps("p", default_sql: "CURRENT_TIMESTAMP") },
    "remove_timestamps"       => ->(on : Statements) { on.remove_timestamps("p") },
    "change_table"            => ->(on : Statements) { on.change_table("p") { |t| t.remove "gone"; t.string "made" } },
  }

  # An empty database file, with one connection for the block, so that
  # temporary triggers and attached databases are there for every statement.
  def self.on_new_database(& : Database -> Nil) : Nil
    M03Fixture.with_second_adapter do |adapter|
      adapter.with_connection do |connection|
        # SQLite's own default; the library of macOS has it on.
        connection.exec "PRAGMA legacy_alter_table = OFF"
        yield Database.new(adapter, connection)
      end
    end
  end

  # A database with the table p, and the tables log, q and other beside it.
  def self.on_table(& : Database -> Nil) : Nil
    on_table_with([] of String) { |database| yield database }
  end

  def self.on_table(*triggers : String, & : Database -> Nil) : Nil
    on_table_with(triggers.to_a) { |database| yield database }
  end

  def self.on_table_with(triggers : Array(String), & : Database -> Nil) : Nil
    on_new_database do |database|
      database.run "CREATE TABLE q(id INTEGER PRIMARY KEY, w TEXT)", "CREATE TABLE other(id INTEGER PRIMARY KEY)", "CREATE TABLE log(m)",
        <<-SQL, "CREATE INDEX by_v ON p (v)", "CREATE INDEX by_q ON p (q_id) WHERE v IS NOT NULL"
        CREATE TABLE p(id INTEGER PRIMARY KEY, v TEXT, gone TEXT, q_id INTEGER, other_id INTEGER REFERENCES other(id),
          created_at TEXT, updated_at TEXT, CONSTRAINT short CHECK (length(v) < 20), UNIQUE (gone))
        SQL
      database.run "INSERT INTO p(id, v, gone) VALUES (1, 'one', 'g1'), (2, 'two', 'g2')"
      triggers.each { |sql| database.run sql }
      yield database
    end
  end

  class Database
    getter statements : Statements

    def initialize(@adapter : Grant::Adapter::Base, @connection : DB::Connection)
      @statements = Statements.new(@adapter)
    end

    def run(*list : String) : Nil
      list.each { |sql| @connection.exec sql }
    end

    # Runs a statement list as a rebuild with a transaction of its own.
    def rebuild(list : Array(String)) : Nil
      Grant::Schema::SqliteRebuildRun.new(@adapter, list).own_transaction
    end

    def texts(sql : String) : Array(String)
      @connection.query_all(sql, as: String)
    end

    def number(sql : String) : Int64
      @connection.scalar(sql).as(Int).to_i64
    end

    # Reads and empties the log of the triggers.
    def log : Array(String)
      list = texts("SELECT CAST(m AS TEXT) FROM log ORDER BY rowid")
      run "DELETE FROM log"
      list
    end

    # The text of each trigger, in the order in which they were created.
    def triggers(schema : String = "main") : Array(String)
      texts("SELECT sql FROM #{schema}.sqlite_master WHERE type = 'trigger' ORDER BY rowid")
    end

    # The whole schema and all rows of p, q and log.
    def picture : Array(String)
      rows = texts("SELECT type || ' ' || name || ' ' || tbl_name || ' ' || coalesce(sql, '') FROM sqlite_master ORDER BY rowid")
      rows.concat texts("SELECT 'temp ' || name || ' ' || sql FROM sqlite_temp_master ORDER BY rowid")
      rows.concat texts("SELECT id || coalesce(v, 'NULL') || coalesce(gone, 'NULL') FROM p ORDER BY id")
      rows.concat texts("SELECT CAST(m AS TEXT) FROM log ORDER BY rowid")
    end

    def migrate(migration : Grant::Schema::Migration) : Nil
      context_for(migration).migrate
    end

    def context_for(migration : Grant::Schema::Migration) : Grant::Schema::MigrationContext
      entry = Grant::Schema::MigrationEntry.new(20261226000001_i64, "RebuildsTable", -> : Grant::Schema::Migration { migration })
      Grant::Schema::MigrationContext.new(@adapter, [entry], verbose: false)
    end
  end

  # Runs the changes it is given.
  class RebuildsTable < Grant::Schema::Migration
    migration_version 20261226000001

    def self.doing(&change : Grant::Schema::Migration -> Nil) : self
      new(change)
    end

    def initialize(@change : Grant::Schema::Migration -> Nil = ->(_migration : Grant::Schema::Migration) { nil })
    end

    def up
      @change.call(self)
    end

    def down
      change_column "p", "v", :text
    end
  end

  class RebuildsTableWithoutTransaction < Grant::Schema::Migration
    migration_version 20261226000002
    disable_ddl_transaction!

    def self.doing(&change : Grant::Schema::Migration -> Nil) : self
      new(change)
    end

    def initialize(@change : Grant::Schema::Migration -> Nil = ->(_migration : Grant::Schema::Migration) { nil })
    end

    def up
      @change.call(self)
    end
  end

  # What refuses: the change must raise, name *name*, and leave all as it was.
  def self.refused(database : Database, name : String, & : -> Nil) : Exception
    before = database.picture
    error = expect_raises(Grant::Schema::InvalidDefinition, "'#{name}' would no longer work") { yield }
    database.picture.should eq before
    error
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe "SQLite table rebuild and triggers (#{Grant.settings.sqlite_engine})" do
    describe "the table's own triggers" do
      triggers = [
        "CREATE TRIGGER bi BEFORE INSERT ON p BEGIN INSERT INTO log VALUES ('bi' || new.v); END",
        "CREATE TRIGGER ai AFTER INSERT ON p BEGIN INSERT INTO log VALUES ('ai' || new.id); END",
        "CREATE TRIGGER bu BEFORE UPDATE ON p BEGIN INSERT INTO log VALUES ('bu' || old.v || new.v); END",
        "CREATE TRIGGER au AFTER UPDATE ON p BEGIN INSERT INTO log VALUES ('au' || old.v || new.v); END",
        "CREATE TRIGGER bd BEFORE DELETE ON p BEGIN INSERT INTO log VALUES ('bd' || old.id); END",
        "CREATE TRIGGER ad AFTER DELETE ON p BEGIN INSERT INTO log VALUES ('ad' || old.id); END",
      ]

      SqliteRebuildTriggers::CHANGES.each do |name, change|
        it "are kept and fire after #{name}, which fires none itself" do
          SqliteRebuildTriggers.on_table do |database|
            triggers.each { |sql| database.run sql }
            change.call(database.statements)
            database.log.should be_empty
            database.triggers.should eq triggers
            database.number("SELECT count(*) FROM p").should eq 2
            database.run "INSERT INTO p(id, v) VALUES (3, 'new')", "UPDATE p SET v = 'up' WHERE id = 3", "DELETE FROM p WHERE id = 3"
            database.log.should eq %w[binew ai3 bunewup aunewup bd3 ad3]
          end
        end
      end

      it "fire for the column after UPDATE OF and under the WHEN condition only" do
        list = [
          "CREATE TRIGGER of_v AFTER UPDATE OF v, id ON p BEGIN INSERT INTO log VALUES ('v'); END",
          "CREATE TRIGGER if_long AFTER UPDATE ON p WHEN length(new.v) > 3 BEGIN INSERT INTO log VALUES ('long'); END",
        ]
        SqliteRebuildTriggers.on_table(list[0], list[1]) do |database|
          database.statements.remove_column("p", "gone")
          database.triggers.should eq list
          database.run "UPDATE p SET q_id = 1 WHERE id = 1"
          database.log.should be_empty
          database.run "UPDATE p SET v = 'longer' WHERE id = 1"
          database.log.sort.should eq %w[long v]
        end
      end

      it "fire in the order they fired in before" do
        list = %w[b c a].map { |name| "CREATE TRIGGER #{name} AFTER INSERT ON p BEGIN INSERT INTO log VALUES ('#{name}'); END" }
        SqliteRebuildTriggers.on_table(list[0], list[1], list[2]) do |database|
          database.run "INSERT INTO p(id) VALUES (3)"
          before = database.log
          before.size.should eq 3
          2.times { database.statements.change_column("p", "v", :string) }
          database.triggers.should eq list
          database.run "INSERT INTO p(id) VALUES (4)"
          database.log.should eq before
        end
      end

      it "keep every character of their text, with any name" do
        list = [
          %(CREATE TRIGGER "a ""b"".c" AFTER INSERT ON "p" -- it's one\nBEGIN INSERT INTO log VALUES ('it''s; END "x"'); END),
          "CREATE TRIGGER größe_Ä after insert on [p] /* v */ begin insert into log values ('ä' || new.v); end",
        ]
        SqliteRebuildTriggers.on_table(list[0], list[1]) do |database|
          database.statements.remove_column("p", "gone")
          database.triggers.should eq list
          database.run "INSERT INTO p(id, v) VALUES (3, 'é')"
          database.log.sort.should eq [%(it's; END "x"), "äé"]
        end
      end

      it "are found when they write the table's name in another letter case" do
        list = ["CREATE TRIGGER tr AFTER INSERT ON P BEGIN INSERT INTO log VALUES (NEW.V); END"]
        SqliteRebuildTriggers.on_table(list[0]) do |database|
          database.statements.change_column("p", "v", :string)
          database.triggers.should eq list
          database.run "INSERT INTO p(id, v) VALUES (3, 'x')"
          database.log.should eq ["x"]
        end
      end

      it "are kept on a table whose name has quotes and spaces" do
        SqliteRebuildTriggers.on_new_database do |database|
          table = %("say ""hi"" Ö")
          trigger = "CREATE TRIGGER tr AFTER INSERT ON #{table} BEGIN INSERT INTO log VALUES (new.v); END"
          database.run "CREATE TABLE log(m)", "CREATE TABLE #{table}(id INTEGER PRIMARY KEY, v TEXT, gone TEXT)", trigger
          database.statements.remove_column(%(say "hi" Ö), "gone")
          database.triggers.should eq [trigger]
          database.run "INSERT INTO #{table} VALUES (1, 'x')"
          database.log.should eq ["x"]
        end
      end

      it "are kept together with several indexes" do
        list = %w[one two three].map { |name| "CREATE TRIGGER #{name} BEFORE DELETE ON p BEGIN INSERT INTO log VALUES ('#{name}'); END" }
        SqliteRebuildTriggers.on_table(list[0], list[1], list[2]) do |database|
          indexes = "SELECT sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL ORDER BY name"
          before = database.texts(indexes)
          before.size.should eq 2
          database.statements.change_column_default("p", "v", to: "x")
          database.texts(indexes).should eq before
          database.triggers.should eq list
        end
      end

      it "may write to the table itself, also with recursive_triggers on" do
        trigger = "CREATE TRIGGER tr AFTER INSERT ON p WHEN new.id < 5 BEGIN INSERT INTO p(id, v) VALUES (new.id + 1, 'more'); END"
        SqliteRebuildTriggers.on_table(trigger) do |database|
          database.run "PRAGMA recursive_triggers = ON"
          database.statements.remove_column("p", "gone")
          database.number("SELECT count(*) FROM p").should eq 2
          database.run "INSERT INTO p(id) VALUES (3)"
          database.number("SELECT count(*) FROM p").should eq 5
        end
      end

      it "are kept in an attached database" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES ('main'); END") do |database|
          database.run "ATTACH ':memory:' AS side", "CREATE TABLE side.p(id INTEGER PRIMARY KEY, v TEXT, gone TEXT)", "CREATE TABLE side.log(m)",
            "CREATE TRIGGER side.tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES ('side'); END"
          kept = {database.triggers("main"), database.triggers("side")}
          database.statements.remove_column("side.p", "gone")
          {database.triggers("main"), database.triggers("side")}.should eq kept
          database.run "INSERT INTO side.p VALUES (1, 'x')", "INSERT INTO main.p(id) VALUES (3)"
          database.texts("SELECT m FROM side.log").should eq ["side"]
          database.log.should eq ["main"]
          database.run "CREATE TRIGGER side.names AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END"
          expect_raises(Grant::Schema::InvalidDefinition, /trigger 'names' .*DROP TRIGGER "side"\."names"/) { database.statements.remove_column("side.p", "v") }
          database.triggers("side").size.should eq 2
          database.run "DETACH side"
        end
      end
    end

    describe "temporary triggers" do
      it "on the table are kept, and those of a table with the same name elsewhere are left alone" do
        SqliteRebuildTriggers.on_table("CREATE TEMP TRIGGER t1 AFTER INSERT ON p BEGIN INSERT INTO log VALUES ('t1'); END") do |database|
          database.run "CREATE TEMP TRIGGER t2 AFTER INSERT ON main.p BEGIN INSERT INTO log VALUES ('t2'); END",
            "CREATE TEMP TRIGGER t3 AFTER INSERT ON q BEGIN INSERT INTO log VALUES ('t3'); END",
            "ATTACH ':memory:' AS side", "CREATE TABLE side.p(id INTEGER PRIMARY KEY)",
            "CREATE TEMP TRIGGER t4 AFTER INSERT ON side.p BEGIN INSERT INTO log VALUES ('t4'); END",
            "INSERT INTO p(id) VALUES (3)"
          order = database.log
          before = database.triggers("temp")
          database.statements.remove_column("p", "gone")
          database.triggers("temp").sort.should eq before.sort
          database.triggers.should be_empty
          database.run "INSERT INTO p(id) VALUES (4)"
          database.log.should eq order
          database.run "INSERT INTO q(id) VALUES (1)", "INSERT INTO side.p VALUES (1)"
          database.log.should eq %w[t3 t4]
          database.run "DETACH side"
        end
      end

      it "that name the removed column raise" do
        SqliteRebuildTriggers.on_table("CREATE TEMP TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END") do |database|
          error = SqliteRebuildTriggers.refused(database, "tr") { database.statements.remove_column("p", "gone") }
          error.message.to_s.should contain %(DROP TRIGGER "temp"."tr")
        end
      end
    end

    describe "triggers and views elsewhere that use the table" do
      it "work as before, INSTEAD OF triggers included" do
        SqliteRebuildTriggers.on_table(
          "CREATE TRIGGER writes AFTER INSERT ON q BEGIN INSERT INTO p(v) VALUES (new.w); END",
          "CREATE TRIGGER reads AFTER DELETE ON q BEGIN INSERT INTO log SELECT count(*) FROM p; END",
          "CREATE VIEW names AS SELECT id, v AS name FROM p",
          "CREATE TRIGGER into_names INSTEAD OF INSERT ON names BEGIN INSERT INTO p(v) VALUES (new.name); END",
          "CREATE TRIGGER of_name INSTEAD OF UPDATE OF name ON names BEGIN UPDATE p SET v = new.name WHERE id = old.id; END",
          "CREATE TRIGGER out_of_names INSTEAD OF DELETE ON names BEGIN DELETE FROM p WHERE id = old.id; END",
        ) do |database|
          before = database.texts("SELECT sql FROM sqlite_master WHERE type IN ('trigger', 'view') ORDER BY name")
          database.statements.remove_column("p", "gone")
          database.texts("SELECT sql FROM sqlite_master WHERE type IN ('trigger', 'view') ORDER BY name").should eq before
          database.texts("SELECT name FROM names ORDER BY id").should eq %w[one two]
          database.run "INSERT INTO q(w) VALUES ('three')", "INSERT INTO names(name) VALUES ('four')",
            "UPDATE names SET name = 'zwei' WHERE id = 2", "DELETE FROM names WHERE id = 1"
          database.texts("SELECT v FROM p ORDER BY id").should eq %w[zwei three four]
          database.run "DELETE FROM q"
          database.log.should eq ["3"]
        end
      end

      SqliteRebuildTriggers::CHANGES.each do |name, change|
        it "are there after #{name}, and a view returns the same rows" do
          SqliteRebuildTriggers.on_table("CREATE VIEW names AS SELECT v FROM p", "CREATE VIEW counted AS SELECT count(*) AS n FROM names") do |database|
            change.call(database.statements)
            database.texts("SELECT v FROM names ORDER BY v").should eq %w[one two]
            database.number("SELECT n FROM counted").should eq 2
            database.number("SELECT count(*) FROM sqlite_master WHERE type = 'view'").should eq 2
          end
        end
      end

      it "raise with their own name when they name the removed column" do
        list = {
          "of_q"        => ["CREATE TRIGGER of_q AFTER INSERT ON q BEGIN UPDATE p SET gone = new.w; END"],
          "v1"          => ["CREATE VIEW v1 AS SELECT gone FROM p"],
          "quoted"      => [%(CREATE VIEW quoted AS SELECT "gone" FROM p)],
          "onto"        => ["CREATE VIEW all_of_p AS SELECT * FROM p", "CREATE TRIGGER onto INSTEAD OF DELETE ON all_of_p BEGIN INSERT INTO log VALUES (old.gone); END"],
          "onto_insert" => ["CREATE VIEW all_of_p AS SELECT * FROM p", "CREATE TRIGGER onto_insert INSTEAD OF INSERT ON all_of_p BEGIN INSERT INTO log VALUES (new.gone); END"],
          "onto_update" => ["CREATE VIEW all_of_p AS SELECT * FROM p", "CREATE TRIGGER onto_update INSTEAD OF UPDATE ON all_of_p BEGIN INSERT INTO log VALUES (old.gone); END"],
          # The first column of made is one that no INSERT may write.
          "on_made" => ["CREATE TABLE made(twice INTEGER AS (id * 2), id INTEGER)",
                        "CREATE TRIGGER on_made AFTER INSERT ON [made] BEGIN INSERT INTO log SELECT gone FROM p; END"],
          # tr is fine; it fires inner.
          "inner" => ["CREATE TRIGGER inner AFTER INSERT ON q BEGIN INSERT INTO log SELECT gone FROM p; END",
                      "CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO q(w) VALUES (new.v); END"],
        }
        list.each do |name, sqls|
          SqliteRebuildTriggers.on_table do |database|
            sqls.each { |sql| database.run sql }
            error = SqliteRebuildTriggers.refused(database, name) { database.statements.remove_column("p", "gone") }
            error.message.to_s.scan("would no longer work").size.should eq 1
          end
        end
      end
    end

    describe "a trigger that cannot work on the new table" do
      bodies = {
        "NEW.column"              => "AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END",
        "OLD.column"              => "BEFORE DELETE ON p BEGIN INSERT INTO log VALUES (old.gone); END",
        "the column in WHEN"      => "AFTER UPDATE ON p WHEN new.gone IS NOT NULL BEGIN INSERT INTO log VALUES (1); END",
        "UPDATE OF the column"    => "AFTER UPDATE OF v, gone ON p BEGIN INSERT INTO log VALUES (1); END",
        "SET of the column"       => "AFTER INSERT ON p BEGIN UPDATE p SET gone = 1; END",
        "INSERT with the column"  => "AFTER DELETE ON p BEGIN INSERT INTO p(gone) VALUES (1); END",
        "INSERT of every column"  => "AFTER DELETE ON p BEGIN INSERT INTO p VALUES (9, 'v', 'g', 1, 1, 'c', 'u'); END",
        "a query of the column"   => "AFTER DELETE ON p BEGIN INSERT INTO log SELECT gone FROM p; END",
        "ON CONFLICT of a key"    => "AFTER DELETE ON p BEGIN INSERT INTO p(id) VALUES (1) ON CONFLICT (gone) DO NOTHING; END",
        "another letter case"     => "AFTER INSERT ON p BEGIN INSERT INTO log VALUES (NEW.GONE); END",
        "a name in double quotes" => %(AFTER INSERT ON p BEGIN INSERT INTO log SELECT "Gone" FROM p; END),
      }

      bodies.each do |how, body|
        it "raises for #{how}, and leaves everything as it was" do
          SqliteRebuildTriggers.on_table("CREATE TRIGGER fine AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END", "CREATE TRIGGER tr #{body}") do |database|
            error = SqliteRebuildTriggers.refused(database, "tr") { database.statements.remove_column("p", "gone") }
            error.message.to_s.should_not contain "'fine'"
            error.message.to_s.should contain %(Run DROP TRIGGER "main"."tr" before this change)
            # The way the message gives.
            database.run "DROP TRIGGER tr"
            database.statements.remove_column("p", "gone")
            database.triggers.size.should eq 1
          end
        end
      end

      it "names each of several" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER a AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END",
          "CREATE TRIGGER b AFTER DELETE ON p BEGIN INSERT INTO log VALUES (old.gone); END") do |database|
          error = SqliteRebuildTriggers.refused(database, "a") { database.statements.remove_column("p", "gone") }
          error.message.to_s.should contain "the trigger 'b' would no longer work"
        end
      end

      it "raises for a conflict target whose unique constraint goes" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER DELETE ON p BEGIN INSERT INTO p(gone) VALUES (1) ON CONFLICT (gone) DO NOTHING; END") do |database|
          error = SqliteRebuildTriggers.refused(database, "tr") { database.statements.remove_unique_constraint("p", ["gone"]) }
          error.message.to_s.should contain "ON CONFLICT"
        end
      end

      it "fails before change_table fills the empty values of another column" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END") do |database|
          database.run "INSERT INTO q(id) VALUES (1)", "UPDATE p SET v = NULL WHERE id = 1", "PRAGMA foreign_keys = OFF"
          change = -> do
            database.statements.change_table("p") do |t|
              t.change_null "v", false, default: "filled"
              t.remove "gone"
            end
          end
          SqliteRebuildTriggers.refused(database, "tr") { change.call }
          database.run "DROP TRIGGER tr", "CREATE TRIGGER tr AFTER UPDATE ON p BEGIN INSERT INTO log VALUES (new.v); END"
          change.call
          database.texts("SELECT v FROM p ORDER BY id").should eq %w[filled two]
          database.log.should eq ["filled"]
        end
      end

      it "leaves foreign keys off while change_table fills empty values, when they were off" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END") do |database|
          database.run "PRAGMA foreign_keys = OFF"
          # No row of other has this id.
          database.statements.change_column_null("p", "other_id", false, default: 99)
          database.number("SELECT count(*) FROM p WHERE other_id = 99").should eq 2
          database.triggers.size.should eq 1
        end
      end

      it "reports the first error and keeps foreign keys on, when the trial run's transaction is over already" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END") do |database|
          # SQLite can end a transaction itself after an error. The ROLLBACK in the list stands for that.
          list = ["UPDATE p SET v = 'filled'", "BEGIN", "ROLLBACK", "DROP INDEX no_such_index", "COMMIT"]
          before = database.picture
          expect_raises(Grant::StatementInvalid, "no such index: no_such_index") { database.rebuild(list) }
          database.picture.should eq before
          database.number("PRAGMA foreign_keys").should eq 1
        end
      end

      it "reports a full disk, changes nothing and keeps foreign keys on" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END") do |database|
          change = -> { database.statements.change_column_null("p", "v", false, default: "filled") }
          before = database.picture
          database.run "PRAGMA max_page_count = 1"
          expect_raises(Grant::StatementInvalid, "database or disk is full") { change.call }
          database.picture.should eq before
          database.number("PRAGMA foreign_keys").should eq 1
          database.run "PRAGMA max_page_count = 1000"
          change.call
          database.triggers.size.should eq 1
        end
      end

      it "raises inside a migration and in one without a transaction" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END") do |database|
          change = ->(migration : Grant::Schema::Migration) { migration.remove_column "p", "gone"; nil }
          database.context_for(SqliteRebuildTriggers::RebuildsTable.new).migrate
          database.context_for(SqliteRebuildTriggers::RebuildsTable.new).rollback
          before = database.picture
          [SqliteRebuildTriggers::RebuildsTable.doing(&change).as(Grant::Schema::Migration), SqliteRebuildTriggers::RebuildsTableWithoutTransaction.doing(&change).as(Grant::Schema::Migration)].each do |migration|
            expect_raises(Exception, /trigger 'tr' would no longer work/) { database.migrate(migration) }
            database.picture.should eq before
            database.number("PRAGMA foreign_keys").should eq 1
          end
        end
      end

      it "leaves the table as it was in a migration that goes on after the error" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END") do |database|
          database.migrate(SqliteRebuildTriggers::RebuildsTable.doing do |migration|
            migration.execute "INSERT INTO q(id, w) VALUES (7, 'kept')"
            expect_raises(Grant::Schema::InvalidDefinition, /trigger 'tr'/) { migration.remove_column "p", "gone" }
          end)
          database.triggers.size.should eq 1
          database.texts("SELECT gone FROM p ORDER BY id").should eq %w[g1 g2]
          database.texts("SELECT w FROM q").should eq ["kept"]
        end
      end
    end

    describe "a trigger that did not work before either" do
      it "is kept as it is" do
        broken = "CREATE TRIGGER lost AFTER INSERT ON p BEGIN INSERT INTO nowhere VALUES (new.v); END"
        calls = "CREATE TRIGGER calls AFTER DELETE ON q BEGIN SELECT only_in_the_app(old.w); END"
        SqliteRebuildTriggers.on_table(broken, calls, "CREATE VIEW lost_view AS SELECT * FROM nowhere") do |database|
          database.statements.remove_column("p", "gone")
          database.triggers.should eq [calls, broken]
        end
      end

      it "does not hide another one that breaks now" do
        SqliteRebuildTriggers.on_table("CREATE TRIGGER lost AFTER INSERT ON p BEGIN INSERT INTO nowhere VALUES (new.v); END",
          "CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.gone); END") do |database|
          error = SqliteRebuildTriggers.refused(database, "tr") { database.statements.remove_column("p", "gone") }
          error.message.to_s.should_not contain "'lost'"
        end
      end

      it "is kept when double quotes meant text all along" do
        list = ["CREATE TRIGGER says AFTER INSERT ON q BEGIN INSERT INTO log VALUES (\"gone\"); END"]
        SqliteRebuildTriggers.on_table(list[0]) do |database|
          database.statements.remove_column("p", "gone")
          database.triggers.should eq list
          database.run "INSERT INTO q(id) VALUES (1)"
          database.log.should eq ["gone"]
        end
      end
    end

    describe "a failure halfway" do
      it "leaves triggers, indexes and rows, with foreign keys on and off" do
        trigger = "CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END"
        {"ON", "OFF"}.each do |keys|
          SqliteRebuildTriggers.on_table(trigger, "CREATE TEMP TRIGGER tt AFTER INSERT ON p BEGIN INSERT INTO log VALUES (2); END") do |database|
            database.run "PRAGMA foreign_keys = #{keys}"
            before = database.picture
            # The copy of the second row fails.
            expect_raises(Grant::StatementInvalid, "CHECK constraint failed: first_only") { database.statements.add_check_constraint("p", "id < 2", name: "first_only") }
            database.picture.should eq before
            database.statements.add_check_constraint("p", "id < 5")
            database.run "INSERT INTO p(id, v) VALUES (3, 'x')"
            database.log.sort.should eq %w[2 x]
          end
        end
      end
    end

    describe "a migration" do
      it "keeps the triggers when it runs, when it fails later and when it is rolled back" do
        trigger = "CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END"
        SqliteRebuildTriggers.on_table(trigger) do |database|
          expect_raises(Exception, /later/) do
            database.migrate(SqliteRebuildTriggers::RebuildsTable.doing { |migration| migration.remove_column "p", "gone"; raise "later" })
          end
          database.triggers.should eq [trigger]
          database.texts("SELECT gone FROM p ORDER BY id").should eq %w[g1 g2]

          context = database.context_for(SqliteRebuildTriggers::RebuildsTable.doing { |migration| migration.remove_column "p", "gone" })
          context.migrate
          database.triggers.should eq [trigger]
          context.rollback
          database.triggers.should eq [trigger]
          database.log.should be_empty
          database.run "INSERT INTO p(id, v) VALUES (3, 'x')"
          database.log.should eq ["x"]
        end
      end
    end

    it "puts PRAGMA legacy_alter_table back to what it was" do
      SqliteRebuildTriggers.on_table("CREATE TRIGGER tr AFTER INSERT ON p BEGIN INSERT INTO log VALUES (new.v); END") do |database|
        [0_i64, 1_i64].each do |value|
          database.run "PRAGMA legacy_alter_table = #{value}"
          database.statements.change_column("p", "v", :string)
          database.number("PRAGMA legacy_alter_table").should eq value
          expect_raises(Grant::StatementInvalid, "CHECK constraint failed: first_only") { database.statements.add_check_constraint("p", "id < 2", name: "first_only") }
          database.number("PRAGMA legacy_alter_table").should eq value
        end
      end
    end

    describe "PRAGMA foreign_keys outside a migration" do
      {"ON" => 1_i64, "OFF" => 0_i64}.each do |keys, value|
        it "stays #{keys} after a change that works" do
          SqliteRebuildTriggers.on_table do |database|
            database.run "PRAGMA foreign_keys = #{keys}"
            database.statements.change_column("p", "v", :string)
            database.number("PRAGMA foreign_keys").should eq value
          end
        end

        it "stays #{keys} after a change that fails" do
          SqliteRebuildTriggers.on_table do |database|
            database.run "PRAGMA foreign_keys = #{keys}"
            expect_raises(Grant::StatementInvalid, "CHECK constraint failed: first_only") { database.statements.add_check_constraint("p", "id < 2", name: "first_only") }
            database.number("PRAGMA foreign_keys").should eq value
          end
        end
      end
    end

    describe "#catalog_sqlite_triggers" do
      it "gives the texts for a recorded change, which lists them after the indexes" do
        recorder = Grant::Schema::RecordingStatements.new(Grant::Schema::Dialect::Sqlite)
        recorder.sqlite_tables["p"] = {"CREATE TABLE p(id INTEGER PRIMARY KEY, v TEXT, gone TEXT)", ["CREATE INDEX by_v ON p (v)"]}
        recorder.catalog_sqlite_triggers("p").should be_empty
        recorder.remove_column_statements("p", "gone").none?(&.includes?("TRIGGER")).should be_true
        list = ["CREATE TRIGGER b AFTER INSERT ON p BEGIN SELECT 1; END", "CREATE TRIGGER a AFTER INSERT ON p BEGIN SELECT 1; END"]
        recorder.sqlite_triggers["p"] = list
        recorder.remove_column_statements("p", "gone")[-5..].should eq ["CREATE INDEX by_v ON p (v)"] + list + ["COMMIT", "PRAGMA foreign_keys = ON"]
      end

      it "reads those of one table, in the order they were created" do
        list = ["CREATE TRIGGER b AFTER INSERT ON P BEGIN SELECT 1; END", "CREATE TRIGGER a AFTER INSERT ON p BEGIN SELECT 1; END"]
        SqliteRebuildTriggers.on_table(list[0], "CREATE TRIGGER c AFTER INSERT ON q BEGIN SELECT 1; END", list[1]) do |database|
          database.statements.catalog_sqlite_triggers("p").should eq list
        end
      end

      context "at the boundary: a table without a trigger" do
        it "is empty, and the change lists none" do
          SqliteRebuildTriggers.on_table do |database|
            database.statements.catalog_sqlite_triggers("p").should be_empty
            database.statements.remove_column_statements("p", "gone").none?(&.includes?("TRIGGER")).should be_true
          end
        end
      end

      context "just past the boundary: a table that is not there" do
        it "is empty, and the change raises" do
          SqliteRebuildTriggers.on_table do |database|
            database.statements.catalog_sqlite_triggers("nowhere").should be_empty
            expect_raises(Grant::Schema::InvalidDefinition, /does not exist/) { database.statements.remove_column("nowhere", "gone") }
          end
        end
      end
    end
  end
end
