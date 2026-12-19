require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"

# The limits `Grant::SQLiteEngine::Limits` declares for what the writer
# stores: the length of a CREATE statement and the columns of a table.

# *statement* padded with trailing spaces to *bytesize* bytes.
private def padded_sql(statement : String, bytesize : UInt32) : String
  statement + " " * (bytesize - statement.bytesize)
end

private def table_sql_with_columns(count : UInt16) : String
  "CREATE TABLE wide (#{(1..count).join(", ") { |index| "c#{index}" }})"
end

private def create_table_in_new_database(sql : String) : Bool
  directory = File.tempname("limits")
  Dir.mkdir_p(directory)
  database = Grant::SQLiteEngine::Database.open(File.join(directory, "limits.db"), read_write: true)
  begin
    database.create_table(sql)
  ensure
    database.close
    FileUtils.rm_rf(directory)
  end
end

private MAX_SQL_BYTES = Grant::SQLiteEngine::Limits::MAX_SQL_BYTES.to_u32
private MAX_COLUMNS   = Grant::SQLiteEngine::Limits::MAX_COLUMNS.to_u16

describe Grant::SQLiteEngine::CreateStatement do
  describe ".table" do
    it "parses a typical statement" do
      Grant::SQLiteEngine::CreateStatement.table("CREATE TABLE t (a, b)").stored_sql.should eq("CREATE TABLE t (a, b)")
    end

    context "at the boundary: a statement of MAX_SQL_BYTES (1,048,576) bytes" do
      it "parses it" do
        Grant::SQLiteEngine::CreateStatement.table(padded_sql("CREATE TABLE t (a)", MAX_SQL_BYTES)).stored_sql.should eq("CREATE TABLE t (a)")
      end
    end

    context "just past the boundary: one byte more, and an empty statement" do
      it "raises LimitExceeded naming the statement length for one byte more" do
        error = expect_raises(Grant::SQLiteEngine::LimitExceeded, /SQL statement length exceeded: 1048577 bytes is more than 1048576/) do
          Grant::SQLiteEngine::CreateStatement.table(padded_sql("CREATE TABLE t (a)", MAX_SQL_BYTES + 1))
        end
        error.limit.should eq("SQL statement length")
      end

      it "raises UnsupportedSQL for an empty statement" do
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, /statement that does not start CREATE TABLE/) do
          Grant::SQLiteEngine::CreateStatement.table("")
        end
      end
    end
  end

  describe ".index" do
    it "parses a typical statement" do
      Grant::SQLiteEngine::CreateStatement.index("CREATE INDEX i ON t (a)").stored_sql.should eq("CREATE INDEX i ON t (a)")
    end

    context "at the boundary: a statement of MAX_SQL_BYTES (1,048,576) bytes" do
      it "parses it" do
        Grant::SQLiteEngine::CreateStatement.index(padded_sql("CREATE INDEX i ON t (a)", MAX_SQL_BYTES)).stored_sql.should start_with("CREATE INDEX i ON t (a)")
      end
    end

    context "just past the boundary: one byte more, and an empty statement" do
      it "raises LimitExceeded naming the statement length for one byte more" do
        expect_raises(Grant::SQLiteEngine::LimitExceeded, /SQL statement length exceeded: 1048577 bytes is more than 1048576/) do
          Grant::SQLiteEngine::CreateStatement.index(padded_sql("CREATE INDEX i ON t (a)", MAX_SQL_BYTES + 1))
        end
      end

      it "raises UnsupportedSQL for an empty statement" do
        expect_raises(Grant::SQLiteEngine::UnsupportedSQL, /statement that does not start CREATE INDEX/) do
          Grant::SQLiteEngine::CreateStatement.index("")
        end
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#create_table" do
    it "creates a typical table of 3 columns" do
      create_table_in_new_database(table_sql_with_columns(3_u16)).should be_true
    end

    context "at the boundary: 1 column and MAX_COLUMNS (2,000) columns" do
      it "creates each table" do
        create_table_in_new_database(table_sql_with_columns(1_u16)).should be_true
        create_table_in_new_database(table_sql_with_columns(MAX_COLUMNS)).should be_true
      end
    end

    context "just past the boundary: 2,001 columns" do
      it "raises LimitExceeded naming SQLITE_MAX_COLUMN" do
        expect_raises(Grant::SQLiteEngine::LimitExceeded, /SQLITE_MAX_COLUMN exceeded: table wide has 2001 columns, more than 2000/) do
          create_table_in_new_database(table_sql_with_columns(MAX_COLUMNS + 1))
        end
      end
    end
  end
end
