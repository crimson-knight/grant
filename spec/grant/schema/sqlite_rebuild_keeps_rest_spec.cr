require "log/spec"
require "../../support/schema_fixture"

# Issue #475 in a migration: the text 'email' beside a column of that name.
class RemovesEmail < Grant::Schema::Migration
  migration_version 20261229000475

  def up : Nil
    remove_column :kr_items, :email
  end

  def down : Nil
    add_column :kr_items, :email, :string
  end
end

module KeepsRest
  def self.run(*list : String) : Nil
    list.each { |sql| SchemaFixture.exec sql }
    SchemaFixture.adapter.reset_schema_caches!
  end

  def self.statements : Grant::Schema::AdapterStatements
    Grant::Schema::AdapterStatements.new(SchemaFixture.adapter)
  end

  def self.texts(sql : String) : Array(String?)
    SchemaFixture.adapter.open(&.query_all(sql, as: String?))
  end

  def self.objects : Array(String?)
    texts("SELECT sql FROM sqlite_schema WHERE tbl_name = 'kr_items' AND sql IS NOT NULL ORDER BY type DESC, name")
  end

  def self.table_text : String
    objects.first.to_s
  end

  # The lines that *block* writes to Grant's log.
  def self.warnings(&) : Array(String)
    lines = [] of String
    Log.capture("grant", :warn) do |logs|
      yield
      logs.@entries.each { |entry| lines << entry.message }
    end
    lines
  end
end

if CURRENT_ADAPTER == "sqlite"
  describe "A change that rebuilds a SQLite table" do
    before_each { KeepsRest.run "DROP TABLE IF EXISTS kr_items", "DROP TABLE IF EXISTS kr_owners", "CREATE TABLE kr_owners(id INTEGER PRIMARY KEY)" }
    after_all { KeepsRest.run "DROP TABLE IF EXISTS kr_items", "DROP TABLE IF EXISTS kr_owners" }

    changes = {
      "remove_column"        => ->(on : Grant::Schema::AdapterStatements) { on.remove_column(:kr_items, :email) },
      "change_column"        => ->(on : Grant::Schema::AdapterStatements) { on.change_column(:kr_items, :email, :string, limit: 80) },
      "add_foreign_key"      => ->(on : Grant::Schema::AdapterStatements) { on.add_foreign_key(:kr_items, :kr_owners, column: :owner_id) },
      "add_check_constraint" => ->(on : Grant::Schema::AdapterStatements) { on.add_check_constraint(:kr_items, "id > 0", name: "positive") },
    }

    changes.each do |name, change|
      it "keeps after #{name} a CHECK and two indexes that hold the column's name as a text" do
        KeepsRest.run "CREATE TABLE kr_items(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, owner_id INTEGER, CONSTRAINT ck CHECK(channel IN ('email', 'sms')))",
          "CREATE INDEX kr_part ON kr_items(channel) WHERE channel <> 'email'", "CREATE UNIQUE INDEX kr_text ON kr_items(channel || 'email')",
          "INSERT INTO kr_items(id, email, channel) VALUES (1, 'a@example.com', 'sms')"
        indexes = KeepsRest.objects[1..]
        KeepsRest.warnings { change.call(KeepsRest.statements) }.should be_empty
        KeepsRest.objects[1..].should eq(indexes)
        indexes.size.should eq(2)
        KeepsRest.table_text.should contain("CONSTRAINT ck CHECK(channel IN ('email', 'sms'))")
        expect_raises(Grant::StatementInvalid, "CHECK constraint failed: ck") { KeepsRest.run "INSERT INTO kr_items(channel) VALUES ('junk')" }
        expect_raises(Grant::StatementInvalid, "UNIQUE constraint failed: index 'kr_text'") { KeepsRest.run "INSERT INTO kr_items(channel) VALUES ('sms')" }
        KeepsRest.texts("SELECT channel FROM kr_items").should eq(["sms"])
      end
    end

    it "keeps the CHECK and both indexes when a migration removes the column" do
      KeepsRest.run "CREATE TABLE kr_items(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, CONSTRAINT ck CHECK(channel IN ('email', 'sms')))",
        "CREATE INDEX kr_part ON kr_items(channel) WHERE channel <> 'email'", "CREATE INDEX kr_text ON kr_items(channel || 'email')"
      entry = Grant::Schema::MigrationEntry.new(20261229000475_i64, "RemovesEmail", -> : Grant::Schema::Migration { RemovesEmail.new })
      context = Grant::Schema::MigrationContext.new(SchemaFixture.adapter, [entry], verbose: false)
      context.migrate
      begin
        KeepsRest.objects.should eq([
          "CREATE TABLE \"kr_items\" (\n  id INTEGER PRIMARY KEY,\n  channel TEXT,\n  CONSTRAINT ck CHECK(channel IN ('email', 'sms'))\n)",
          "CREATE INDEX kr_part ON kr_items(channel) WHERE channel <> 'email'",
          "CREATE INDEX kr_text ON kr_items(channel || 'email')",
        ])
      ensure
        context.rollback
      end
    end

    # Grant's engine takes é and É for one name (#496).
    if GRANT_SQLITE_ENGINE == :grant
      pending "keeps the values of the columns é and É (#496)"
    else
      {
        "remove_column"        => ->(on : Grant::Schema::AdapterStatements) { on.remove_column(:kr_items, :note) },
        "change_column"        => ->(on : Grant::Schema::AdapterStatements) { on.change_column(:kr_items, :note, :string, limit: 80) },
        "add_foreign_key"      => ->(on : Grant::Schema::AdapterStatements) { on.add_foreign_key(:kr_items, :kr_owners, column: :owner_id) },
        "add_check_constraint" => ->(on : Grant::Schema::AdapterStatements) { on.add_check_constraint(:kr_items, "id > 0", name: "positive") },
      }.each do |name, change|
        it "keeps the values of the columns é and É after #{name}" do
          KeepsRest.run %(CREATE TABLE kr_items(id INTEGER PRIMARY KEY, note TEXT, owner_id INTEGER, "é" TEXT, "É" TEXT, UNIQUE (note))),
            "INSERT INTO kr_items VALUES (1, 'n', NULL, 'small', 'large')"
          change.call(KeepsRest.statements)
          KeepsRest.texts(%(SELECT "é" || ',' || "É" FROM kr_items)).should eq(["small,large"])
        end
      end

      it "removes É alone, with its index, and keeps é with its own" do
        KeepsRest.run %(CREATE TABLE kr_items(id INTEGER PRIMARY KEY, "é" TEXT, "É" TEXT)), %(CREATE INDEX kr_large ON kr_items("É")),
          %(CREATE INDEX kr_small ON kr_items("é")), "INSERT INTO kr_items VALUES (1, 'small', 'large')"
        KeepsRest.statements.remove_column(:kr_items, "É")
        KeepsRest.objects.should eq([%(CREATE TABLE "kr_items" (\n  id INTEGER PRIMARY KEY,\n  "é" TEXT\n)), %(CREATE INDEX kr_small ON kr_items("é"))])
        KeepsRest.texts(%(SELECT "é" FROM kr_items)).should eq(["small"])
      end
    end

    it "removes a constraint and an index that name the column, and logs one line about each" do
      KeepsRest.run "CREATE TABLE kr_items(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, CONSTRAINT one_email UNIQUE (email), CHECK (email <> ''))",
        "CREATE INDEX kr_both ON kr_items(channel, email)"
      KeepsRest.warnings { KeepsRest.statements.remove_column(:kr_items, :email) }.should eq([
        "Removing the column 'email' of 'kr_items' also removes the constraint 'one_email', which uses it",
        "Removing the column 'email' of 'kr_items' also removes the constraint CHECK (email <> ''), which uses it",
        "Removing the column 'email' of 'kr_items' also removes the index 'kr_both', which uses it",
      ])
      KeepsRest.objects.should eq(["CREATE TABLE \"kr_items\" (\n  id INTEGER PRIMARY KEY,\n  channel TEXT\n)"])
    end

    it "changes nothing when the CHECK of another column names the column" do
      KeepsRest.run %(CREATE TABLE kr_items(id INTEGER PRIMARY KEY, email TEXT, channel TEXT CHECK (channel <> "email"))),
        "CREATE INDEX kr_email ON kr_items(email)", "INSERT INTO kr_items VALUES (1, 'a', 'b')"
      before = KeepsRest.objects
      lines = KeepsRest.warnings do
        expect_raises(Grant::Schema::InvalidDefinition, "Cannot remove 'email': the definition of the column 'channel' of 'kr_items' uses it") do
          KeepsRest.statements.remove_column(:kr_items, :email)
        end
      end
      lines.should be_empty
      KeepsRest.objects.should eq(before)
      KeepsRest.texts("SELECT email FROM kr_items").should eq(["a"])
    end

    it "removes the column when the same change rewrites the other column's CHECK" do
      KeepsRest.run "CREATE TABLE kr_items(id INTEGER PRIMARY KEY, email TEXT, channel TEXT CHECK (channel <> email))"
      KeepsRest.statements.change_table(:kr_items) do |t|
        t.remove :email
        t.change :channel, :string
      end
      KeepsRest.texts("SELECT name FROM pragma_table_info('kr_items')").should eq(["id", "channel"])
    end

    it "takes a CHECK that names the table before the column" do
      KeepsRest.run "CREATE TABLE kr_items(id INTEGER PRIMARY KEY, email TEXT, channel TEXT, CHECK (kr_items.channel <> 'junk'))"
      KeepsRest.statements.remove_column(:kr_items, :email)
      expect_raises(Grant::StatementInvalid, "CHECK constraint failed: channel <> 'junk'") { KeepsRest.run "INSERT INTO kr_items(channel) VALUES ('junk')" }
      KeepsRest.run "INSERT INTO kr_items(channel) VALUES ('mail')"
    end
  end
end
