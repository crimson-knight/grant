require "../../support/schema_fixture"

describe "Schema renames on #{CURRENT_ADAPTER}" do
  adapter = SchemaFixture.adapter
  statements = Grant::Schema::AdapterStatements.new(adapter)

  after_each do
    SchemaFixture.exec "DROP VIEW IF EXISTS tc_view" if CURRENT_ADAPTER == "sqlite"
    %w[tc_source tc_other tc_changed tc_contact].each do |table|
      SchemaFixture.exec "DROP TABLE IF EXISTS #{table}"
    end
    adapter.reset_schema_caches!
  end

  if CURRENT_ADAPTER == "sqlite"
    it "keeps an alias in a view through rename_table on #{GRANT_SQLITE_ENGINE}" do
      adapter.with_connection do |connection|
        if connection.is_a?(Grant::SQLite3::Connection)
          if GRANT_SQLITE_ENGINE == :grant
            connection.engine_database.should be_a(Grant::SQLite3::Engine::GrantEngine::Database)
          else
            connection.engine_database.should be_a(Grant::SQLite3::Engine::LibSQLite3Engine::Database)
          end
        else
          fail "expected a SQLite connection"
        end
        legacy = connection.scalar("PRAGMA legacy_alter_table")
        begin
          connection.exec "PRAGMA legacy_alter_table = OFF"
          connection.exec "CREATE TABLE tc_source(b)"
          connection.exec "CREATE TABLE tc_other(b)"
          connection.exec "INSERT INTO tc_source VALUES ('one')"
          connection.exec "INSERT INTO tc_other VALUES ('two')"
          view = "CREATE VIEW tc_view AS SELECT tc_source.b FROM tc_other AS tc_source"
          connection.exec view
          adapter.reset_schema_caches!
          connection.scalar("SELECT * FROM tc_view").should eq("two")
          statements.rename_table(:tc_source, :tc_changed)
          connection.scalar("SELECT sql FROM sqlite_schema WHERE name = 'tc_view'").should eq(view)
          connection.scalar("SELECT * FROM tc_view").should eq("two")
          connection.scalar("SELECT * FROM tc_changed").should eq("one")
        ensure
          connection.exec "PRAGMA legacy_alter_table = #{legacy}"
        end
      end
    end
  end

  it "keeps both channel values and rejects a third after rename_column" do
    SchemaFixture.exec "CREATE TABLE tc_contact(email VARCHAR(50), channel VARCHAR(20) CONSTRAINT tc_channel CHECK(channel IN ('email', 'sms')))"
    SchemaFixture.exec "INSERT INTO tc_contact VALUES ('a@x', 'email'), ('b@x', 'sms')"
    adapter.reset_schema_caches!
    statements.rename_column(:tc_contact, :email, :mail)
    SchemaFixture.exec "INSERT INTO tc_contact(mail, channel) VALUES ('c@x', 'email'), ('d@x', 'sms')"
    message = case CURRENT_ADAPTER
              when "pg"    then %(violates check constraint "tc_channel")
              when "mysql" then "Check constraint 'tc_channel' is violated"
              else              "CHECK constraint failed: tc_channel"
              end
    expect_raises(Grant::StatementInvalid, message) do
      SchemaFixture.exec "INSERT INTO tc_contact(mail, channel) VALUES ('junk', 'junk')"
    end
    adapter.open(&.scalar("SELECT count(*) FROM tc_contact")).should eq(4)
    adapter.open(&.scalar("SELECT count(*) FROM tc_contact WHERE channel = 'email' AND mail IN ('a@x', 'c@x')")).should eq(2)
  end
end
