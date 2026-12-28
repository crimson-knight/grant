require "../../support/schema_fixture"

if CURRENT_ADAPTER == "sqlite"
  describe Grant::Schema::AdapterStatements do
    statements = Grant::Schema::AdapterStatements.new(SchemaFixture.adapter)
    count = -> { SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM batch_first")) }
    before_each do
      SchemaFixture.exec "CREATE TABLE batch_first(id INTEGER, created_at TEXT)"
      SchemaFixture.exec "INSERT INTO batch_first VALUES (1, 'original')"
    end
    after_each do
      SchemaFixture.exec "DROP TABLE IF EXISTS batch_first"
      SchemaFixture.exec "DROP TABLE IF EXISTS batch_second"
      SchemaFixture.adapter.reset_schema_caches!
    end

    describe "#execute_together" do
      it "runs a single statement once" do
        statements.execute_together(["INSERT INTO batch_first VALUES (2, 'second')"])
        count.call.should eq(2)
      end
      context "at the boundary of an empty batch" do
        it "leaves the table alone" do
          statements.execute_together([] of String)
          count.call.should eq(1)
        end
      end
      context "just past the boundary of a single statement" do
        it "keeps an outer transaction usable after rolling back the pair" do
          statements.transaction do |inner|
            inner.execute("INSERT INTO batch_first VALUES (2, 'outer')")
            expect_raises(Grant::StatementInvalid, "no such table: batch_missing") do
              inner.execute_together(["DELETE FROM batch_first", "DROP TABLE batch_missing"])
            end
            count.call.should eq(2)
          end
          count.call.should eq(2)
        end

        it "reports the error of the statement when SQLite has ended the transaction itself" do
          SchemaFixture.exec "CREATE TRIGGER batch_stop BEFORE DELETE ON batch_first BEGIN SELECT RAISE(ROLLBACK, 'rows are kept'); END"
          expect_raises(Grant::StatementInvalid, "rows are kept") do
            statements.execute_together(["INSERT INTO batch_first VALUES (2, 'second')", "DELETE FROM batch_first"])
          end
          count.call.should eq(1)
        end
      end
    end

    describe "#create_table" do
      it "commits a successful call" do
        statements.create_table(:batch_second, &.string(:email))
        SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM sqlite_schema WHERE tbl_name='batch_second'")).should eq(1)
      end

      context "at the boundary of two valid statements" do
        it "finishes both changes" do
          statements.create_table(:batch_second) do |table|
            table.string :email
            table.index :email
          end
          SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM sqlite_schema WHERE tbl_name='batch_second'")).should eq(2)
        end
      end

      context "just past the boundary with a failing later statement" do
        it "restores the old rows when the inline index of a forced replacement fails" do
          SchemaFixture.exec "CREATE TABLE batch_second(id INTEGER)"
          SchemaFixture.exec "CREATE INDEX batch_taken ON batch_second(id)"
          expect_raises(Grant::StatementInvalid, "index batch_taken already exists") do
            statements.create_table(:batch_first, force: true) do |table|
              table.string :email
              table.index :email, name: "batch_taken"
            end
          end
          SchemaFixture.adapter.open(&.scalar("SELECT created_at FROM batch_first")).should eq("original")
        end
      end
    end

    describe "#drop_table" do
      it "commits a successful call" do
        statements.drop_table(:batch_first)
        SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM sqlite_schema WHERE name IN ('batch_first', 'batch_second')")).should eq(0)
      end

      context "at the boundary of two valid statements" do
        it "finishes both changes" do
          SchemaFixture.exec "CREATE TABLE batch_second(id INTEGER)"
          statements.drop_table(:batch_first, :batch_second)
          SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM sqlite_schema WHERE name IN ('batch_first', 'batch_second')")).should eq(0)
        end
      end

      context "just past the boundary with a failing later statement" do
        it "restores the first table when the second is missing" do
          expect_raises(Grant::StatementInvalid, "no such table: batch_second") { statements.drop_table(:batch_first, :batch_second) }
          count.call.should eq(1)
        end
      end
    end

    describe "#add_timestamps" do
      it "commits a successful call" do
        SchemaFixture.exec "CREATE TABLE batch_second(id INTEGER)"
        statements.add_timestamps(:batch_second, null: true)
        SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM pragma_table_info('batch_second')")).should eq(3)
      end

      context "at the boundary of one existing row" do
        it "finishes both changes" do
          SchemaFixture.exec "CREATE TABLE batch_second(id INTEGER)"
          SchemaFixture.exec "INSERT INTO batch_second(id) VALUES (7)"
          statements.add_timestamps(:batch_second, null: true)
          SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM pragma_table_info('batch_second')")).should eq(3)
          SchemaFixture.adapter.open(&.scalar("SELECT id FROM batch_second")).should eq(7)
        end
      end

      context "just past the boundary with a failing later statement" do
        it "undoes created_at when updated_at already exists" do
          SchemaFixture.exec "ALTER TABLE batch_first RENAME COLUMN created_at TO updated_at"
          expect_raises(Grant::StatementInvalid, "duplicate column name: updated_at") { statements.add_timestamps(:batch_first, null: true) }
          SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM pragma_table_info('batch_first') WHERE name='created_at'")).should eq(0)
          SchemaFixture.adapter.open(&.scalar("SELECT updated_at FROM batch_first")).should eq("original")
        end
      end
    end

    describe "#remove_timestamps" do
      it "commits a successful call" do
        SchemaFixture.exec "CREATE TABLE batch_second(id INTEGER, created_at TEXT, updated_at TEXT)"
        statements.remove_timestamps(:batch_second)
        SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM pragma_table_info('batch_second')")).should eq(1)
      end

      context "at the boundary of one existing row" do
        it "finishes both changes" do
          SchemaFixture.exec "CREATE TABLE batch_second(id INTEGER, created_at TEXT, updated_at TEXT)"
          SchemaFixture.exec "INSERT INTO batch_second(id) VALUES (7)"
          statements.remove_timestamps(:batch_second)
          SchemaFixture.adapter.open(&.scalar("SELECT count(*) FROM pragma_table_info('batch_second')")).should eq(1)
          SchemaFixture.adapter.open(&.scalar("SELECT id FROM batch_second")).should eq(7)
        end
      end

      context "just past the boundary with a failing later statement" do
        it "restores created_at and its value when updated_at is missing" do
          expect_raises(Grant::StatementInvalid, %(no such column: ""updated_at"")) { statements.remove_timestamps(:batch_first) }
          SchemaFixture.adapter.open(&.scalar("SELECT created_at FROM batch_first")).should eq("original")
        end
      end
    end
  end
end
