require "spec"
require "file_utils"
require "../../../src/grant/sqlite_engine"

# The limits `Grant::SQLiteEngine::Limits` declares for what the writer
# stores: the length of a CREATE statement and the columns of a table.

# "CREATE TABLE t (a)" padded with trailing spaces to *bytesize* bytes.
private def create_table_sql(bytesize : Int32) : String
  statement = "CREATE TABLE t (a)"
  statement + " " * (bytesize - statement.bytesize)
end

private def table_sql_with_columns(count : Int32) : String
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

describe Grant::SQLiteEngine::CreateStatement do
  describe ".table" do
    context "at the upper edge: a statement of MAX_SQL_BYTES (1,048,576) bytes" do
      it "parses it" do
        Grant::SQLiteEngine::CreateStatement.table(create_table_sql(Grant::SQLiteEngine::Limits::MAX_SQL_BYTES)).stored_sql.should eq("CREATE TABLE t (a)")
      end
    end

    context "one step outside: one byte more" do
      it "raises LimitExceeded naming the statement length" do
        error = expect_raises(Grant::SQLiteEngine::LimitExceeded, /SQL statement length exceeded: 1048577 bytes is more than 1048576/) do
          Grant::SQLiteEngine::CreateStatement.table(create_table_sql(Grant::SQLiteEngine::Limits::MAX_SQL_BYTES + 1))
        end
        error.limit.should eq("SQL statement length")
      end
    end
  end
end

describe Grant::SQLiteEngine::Database do
  describe "#create_table" do
    context "at the upper edge: MAX_COLUMNS (2,000) columns" do
      it "creates the table" do
        create_table_in_new_database(table_sql_with_columns(Grant::SQLiteEngine::Limits::MAX_COLUMNS)).should be_true
      end
    end

    context "one step outside: 2,001 columns" do
      it "raises LimitExceeded naming SQLITE_MAX_COLUMN" do
        expect_raises(Grant::SQLiteEngine::LimitExceeded, /SQLITE_MAX_COLUMN exceeded: table wide has 2001 columns, more than 2000/) do
          create_table_in_new_database(table_sql_with_columns(Grant::SQLiteEngine::Limits::MAX_COLUMNS + 1))
        end
      end
    end
  end
end
