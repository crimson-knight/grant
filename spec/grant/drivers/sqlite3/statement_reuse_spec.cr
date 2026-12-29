require "../../../spec_helper"

{% skip_file unless (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}

# One prepared statement of `DB` that runs again after a write the table
# refused, and what the connection says about its last call after each run.
private module StatementReuse
  extend self

  REFUSED       = "CHECK constraint failed: small"
  REFUSED_STATE = {19, REFUSED}
  QUIET_STATE   = {0, "not an error"}

  # A connection to a new file with a table that takes numbers below 10.
  def with_connection(& : DB::Connection ->) : Nil
    path = File.tempname("grant_statement_reuse", ".sqlite3")
    connection = DB.connect("sqlite3:#{path}")
    begin
      connection.exec("CREATE TABLE digits (n INTEGER, CONSTRAINT small CHECK (n < 10))")
      yield connection
    ensure
      connection.close
      File.delete?(path)
    end
  end

  # The code and the message of the connection's last call.
  def error_state(connection : DB::Connection) : {Int32, String}
    database = connection.as(Grant::SQLite3::Connection).engine_database
    {database.error_code, database.error_message}
  end

  def rows(connection : DB::Connection) : Array(Int64)
    connection.query_all("SELECT n FROM digits ORDER BY n", as: Int64)
  end
end

describe Grant::SQLite3::Statement do
  describe "#exec" do
    it "runs the same statement again after a refused write" do
      StatementReuse.with_connection do |connection|
        statement = connection.prepared("INSERT INTO digits (n) VALUES (?)")
        statement.exec(9).rows_affected.should eq(1)
        expect_raises(Grant::SQLite3::Exception, StatementReuse::REFUSED) { statement.exec(10) }
        StatementReuse.error_state(connection).should eq(StatementReuse::REFUSED_STATE)

        statement.exec(8).rows_affected.should eq(1)
        StatementReuse.error_state(connection).should eq(StatementReuse::QUIET_STATE)
        StatementReuse.rows(connection).should eq([8, 9])
      end
    end

    context "at the boundary: the largest number the table takes, twice in a row" do
      it "writes both rows" do
        StatementReuse.with_connection do |connection|
          statement = connection.prepared("INSERT INTO digits (n) VALUES (?)")
          2.times { statement.exec(9).rows_affected.should eq(1) }
          StatementReuse.error_state(connection).should eq(StatementReuse::QUIET_STATE)
          StatementReuse.rows(connection).should eq([9, 9])
        end
      end
    end

    context "just past the boundary: a write refused twice in a row" do
      it "raises each time, and then takes the next row" do
        StatementReuse.with_connection do |connection|
          statement = connection.prepared("INSERT INTO digits (n) VALUES (?)")
          2.times do
            expect_raises(Grant::SQLite3::Exception, StatementReuse::REFUSED) { statement.exec(10) }
            StatementReuse.error_state(connection).should eq(StatementReuse::REFUSED_STATE)
          end
          statement.exec(7)
          StatementReuse.error_state(connection).should eq(StatementReuse::QUIET_STATE)
          StatementReuse.rows(connection).should eq([7])
        end
      end
    end
  end

  describe "#query" do
    it "runs the same statement again after a refused write" do
      StatementReuse.with_connection do |connection|
        statement = connection.prepared("INSERT INTO digits (n) VALUES (?) RETURNING n")
        expect_raises(Grant::SQLite3::Exception, StatementReuse::REFUSED) { statement.query(10, &.move_next) }
        # Closing the result set raised nothing new and kept the error.
        StatementReuse.error_state(connection).should eq(StatementReuse::REFUSED_STATE)

        returned = statement.query(8) do |result_set|
          result_set.move_next.should be_true
          result_set.read(Int64).tap { result_set.move_next.should be_false }
        end
        returned.should eq(8)
        StatementReuse.error_state(connection).should eq(StatementReuse::QUIET_STATE)
        StatementReuse.rows(connection).should eq([8])
      end
    end

    context "at the boundary: a row left unread" do
      it "gives the next run its own row" do
        StatementReuse.with_connection do |connection|
          statement = connection.prepared("INSERT INTO digits (n) VALUES (?) RETURNING n")
          statement.query(9) { }
          statement.scalar(8).should eq(8)
          StatementReuse.error_state(connection).should eq(StatementReuse::QUIET_STATE)
        end
      end
    end

    context "just past the boundary: the refused run is a write, the next a query" do
      it "gives the query its row" do
        StatementReuse.with_connection do |connection|
          statement = connection.prepared("INSERT INTO digits (n) VALUES (?) RETURNING n")
          expect_raises(Grant::SQLite3::Exception, StatementReuse::REFUSED) { statement.exec(10) }
          StatementReuse.error_state(connection).should eq(StatementReuse::REFUSED_STATE)
          statement.scalar(9).should eq(9)
          StatementReuse.error_state(connection).should eq(StatementReuse::QUIET_STATE)
          StatementReuse.rows(connection).should eq([9])
        end
      end
    end
  end
end
