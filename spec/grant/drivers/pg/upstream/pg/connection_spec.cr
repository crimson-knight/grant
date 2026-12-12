require "spec"

{% skip_file unless env("CURRENT_ADAPTER") == "pg" %}

require "../spec_helper"

describe Grant::PG::Connection, "#initialize" do
  it "raises on bad connections" do
    expect_raises(DB::ConnectionRefused) {
      DB.open("postgres://localhost:59321")
    }
  end

  it "set application name" do
    URI.parse(PG_DRIVER_DB_URL).tap do |uri|
      # Keep the URL's own parameters (the TLS settings among them).
      params = uri.query_params
      params["application_name"] = "specs"
      uri.query = params.to_s
      DB.open(uri.to_s) do |db|
        db.query_one("SHOW application_name", as: String).should eq("specs")
      end
    end
  end
end

# Opens one connection, runs the block on it, then closes it and runs the
# block again, so each spec sees an open and a closed connection.
private def with_open_then_closed_pg_connection(&block : DB::Connection ->)
  connection = DB.connect(PG_DRIVER_DB_URL)
  begin
    block.call(connection)
  ensure
    connection.close
  end
  block.call(connection)
end

describe Grant::PG::Connection, "#driver_name" do
  context "golden behavior" do
    it "returns postgres, a name the driver registers" do
      with_pg_driver_connection do |conn|
        conn.driver_name.should eq("postgres")
        DB.driver_class(conn.driver_name).should eq(Grant::PG::Driver)
      end
    end
  end

  context "at the boundary" do
    it "returns postgres for a connection checked out of a pool" do
      with_pg_driver_db do |db|
        db.using_connection(&.driver_name).should eq("postgres")
      end
    end
  end

  context "just past the boundary" do
    it "returns postgres once the connection is closed, though the connection refuses queries" do
      with_open_then_closed_pg_connection(&.driver_name.should(eq("postgres")))
      DB.connect(PG_DRIVER_DB_URL) do |conn|
        conn.close
        conn.driver_name.should eq("postgres")
        expect_raises(DB::ConnectionLost) { conn.scalar("SELECT 1") }
      end
    end
  end
end

describe Grant::PG::Connection, "#server_name" do
  context "golden behavior" do
    it "returns PostgreSQL" do
      with_pg_driver_connection do |conn|
        conn.server_name.should eq("PostgreSQL")
      end
    end
  end

  context "at the boundary" do
    it "returns PostgreSQL for a connection checked out of a pool" do
      with_pg_driver_db do |db|
        db.using_connection(&.server_name).should eq("PostgreSQL")
      end
    end
  end

  context "just past the boundary" do
    it "returns PostgreSQL once the connection is closed, not the driver name" do
      with_open_then_closed_pg_connection(&.server_name.should_not(eq("postgres")))
      with_open_then_closed_pg_connection(&.server_name.should(eq("PostgreSQL")))
    end
  end
end

describe Grant::PG::Connection, "#server_version" do
  context "golden behavior" do
    it "returns the version the server reported at startup" do
      with_pg_driver_connection do |conn|
        conn.server_version.should eq(conn.scalar("SHOW server_version"))
      end
    end
  end

  context "at the boundary" do
    it "returns a version whose major number is server_version_num's" do
      with_pg_driver_connection do |conn|
        reported_version = conn.server_version || fail "server_version is nil"
        major = conn.scalar("SHOW server_version_num").as(String).to_i // 10000
        reported_version.split('.').first.to_i.should eq(major)
      end
    end
  end

  context "just past the boundary" do
    it "returns the startup version once the connection is closed, without the server" do
      DB.connect(PG_DRIVER_DB_URL) do |conn|
        startup_version = conn.server_version
        startup_version.should_not be_nil
        conn.close
        conn.server_version.should eq(startup_version)
        expect_raises(DB::ConnectionLost) { conn.scalar("SHOW server_version") }
      end
    end
  end
end

describe Grant::PG::Connection, "#on_notice" do
  it "sends notices to on_notice" do
    last_notice = nil
    PG_DRIVER_DB.using_connection do |conn|
      conn.on_notice do |notice|
        last_notice = notice
      end
    end

    PG_DRIVER_DB.using_connection do |conn|
      conn.exec_all <<-SQL
        SET client_min_messages TO notice;
        DO language plpgsql $$
        BEGIN
          RAISE NOTICE 'hello, world!';
        END
        $$;
      SQL
    end

    last_notice.should_not eq(nil)
    last_notice.to_s.should eq("NOTICE:  hello, world!\n")
  end
end

describe Grant::PG::Connection, "#on_notification" do
  it "does listen/notify within same connection" do
    last_note = nil
    with_pg_driver_db do |db|
      db.using_connection do |conn|
        conn.on_notification { |note| last_note = note }

        conn.exec("listen somechannel")
        conn.exec("notify somechannel, 'do a thing'")
      end
    end

    last_note.not_nil!.channel.should eq("somechannel")
    last_note.not_nil!.payload.should eq("do a thing")
  end
end

describe Grant::PG, "#listen" do
  it "opens a special listen only connection" do
    got = false
    ch = Channel(Nil).new
    conn = Grant::PG.connect_listen(PG_DRIVER_DB_URL, "foo", "bar") do |n|
      got = true
      ch.send(nil)
    end

    begin
      got.should eq(false)

      PG_DRIVER_DB.exec("notify wrong, 'hello'")
      got.should eq(false)

      PG_DRIVER_DB.exec("notify foo, 'hello'")
      ch.receive
      got.should eq(true)
      got = false

      PG_DRIVER_DB.exec("notify bar, 'hello'")
      ch.receive
      got.should eq(true)
    ensure
      conn.close
    end
  end
end

describe Grant::PG, "#read_next_row_start" do
  it "handles reading a notice" do
    with_pg_driver_connection do |db|
      db.exec "SET client_min_messages TO notice"
      db.exec <<-SQL
        CREATE OR REPLACE FUNCTION foo() RETURNS integer AS $$
        BEGIN
          RAISE NOTICE 'foo';
          RAISE NOTICE 'bar';
          RETURN 42;
        END;
        $$ LANGUAGE plpgsql;
        SQL

      received_notices = [] of String
      db.on_notice do |notice|
        received_notices << notice.message
      end
      db.scalar("SELECT foo()").should eq 42
      received_notices.should eq ["foo", "bar"]

      db.exec("DROP FUNCTION foo()")
    end
  end
end

describe Grant::PG, "#time_zone" do
  it "reads time zones from server parameters" do
    with_pg_driver_connection do |db|
      db.exec "SET TIME ZONE 'America/Los_Angeles'"
      now = db.query_one "SELECT now()", as: Time

      now.location.should eq Time::Location.load("America/Los_Angeles")

      db.transaction do |txn|
        db.exec "SET LOCAL TIME ZONE 'America/New_York'"
        now = db.query_one "SELECT now()", as: Time
        now.location.should eq Time::Location.load("America/New_York")
      end

      now = db.query_one "SELECT now()", as: Time
      now.location.should eq Time::Location.load("America/Los_Angeles")
    end
  end
end

describe Grant::PG, "#clear_time_zone_cache" do
  it "returns an empty hash, trusting that that means it's been cleared" do
    with_pg_driver_connection do |db|
      db.clear_time_zone_cache.should be_empty
    end
  end
end

describe Grant::PG, "COPY" do
  it "properly handles partial reads and consumes data on early close" do
    with_pg_driver_connection do |db|
      io = db.exec_copy "COPY (VALUES (1), (333)) TO STDOUT"
      io.read_char.should eq '1'
      io.read_char.should eq '\n'
      io.read_char.should eq '3'
      io.read_char.should eq '3'
      io.close
      db.scalar("select 1").should eq(1)
    end
  end

  if "survives a COPY FROM STDIN and COPY TO STDOUT round-trip"
    with_pg_driver_connection do |db|
      data = "123\tdata\n\\N\t\\N\n"
      db.exec("CREATE TEMPORARY TABLE IF NOT EXISTS copy_test (a int, b text)")

      wr = db.exec_copy "COPY copy_test FROM STDIN"
      wr << data
      wr.close

      rd = db.exec_copy "COPY copy_test TO STDOUT"
      rd.gets_to_end.should eq data

      db.exec("DROP TABLE copy_test")
    end
  end
end
