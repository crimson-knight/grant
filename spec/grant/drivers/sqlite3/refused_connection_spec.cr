require "../../../spec_helper"
require "../../../support/sqlite_engine/file_check"

# A connection whose URL cannot be carried out is refused with
# `DB::ConnectionRefused`. The app never gets it, so nobody else can close
# what it had open.
private module RefusedConnection
  # Yields the path of a WAL database with one connection open on it, on
  # *engine*.
  def self.with_a_held_database(engine : Symbol, & : String, DB::Connection ->) : Nil
    before = Grant.settings.sqlite_engine
    folder = File.tempname("grant_refused_connection")
    Dir.mkdir(folder)
    path = File.join(folder, "app.db")
    Grant.settings.sqlite_engine = engine
    holder = DB.connect("sqlite3:#{path}?journal_mode=wal")
    begin
      holder.exec "CREATE TABLE t(a)"
      holder.exec "CREATE INDEX i ON t(a)"
      holder.exec "INSERT INTO t VALUES (1)"
      yield path, holder
    ensure
      holder.close
    end
    SQLiteFileCheck.expect_sound(path, {1, 2})
  ensure
    Grant.settings.sqlite_engine = before if before
    FileUtils.rm_rf(folder) if folder
  end

  def self.open_descriptor_count : Int32
    Dir.children("/dev/fd").size
  end
end

describe "A refused SQLite connection" do
  {:grant, :libsqlite3}.each do |engine|
    it "keeps no lock, so the next one opens once the other connection has closed, on #{engine}" do
      RefusedConnection.with_a_held_database(engine) do |path, holder|
        50.times do
          expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{path}?journal_mode=delete") }
        end
        holder.close
        connection = DB.connect("sqlite3:#{path}?journal_mode=delete")
        connection.scalar("PRAGMA journal_mode").should eq("delete")
        connection.exec "INSERT INTO t VALUES (2)"
        connection.close
      end
    end

    it "says why, on #{engine}" do
      RefusedConnection.with_a_held_database(engine) do |path, holder|
        holder.exec "INSERT INTO t VALUES (2)"
        error = expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{path}?journal_mode=delete") }
        error.cause.try(&.message).should eq("database is locked")
      end
    end

    {% unless flag?(:win32) %}
      it "keeps no descriptor, on #{engine}" do
        RefusedConnection.with_a_held_database(engine) do |path, holder|
          holder.exec "INSERT INTO t VALUES (2)"
          open_count = 0
          20.times do |round|
            expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{path}?journal_mode=delete") }
            expect_raises(DB::ConnectionRefused) { DB.connect("sqlite3:#{File.dirname(path)}") }
            open_count = RefusedConnection.open_descriptor_count if round == 1
          end
          RefusedConnection.open_descriptor_count.should eq(open_count)
        end
      end

      it "leaves as many descriptors as connections when others open and close beside one that stays, on #{engine}" do
        RefusedConnection.with_a_held_database(engine) do |path, holder|
          holder.exec "INSERT INTO t VALUES (2)"
          open_count = 0
          20.times do |round|
            connection = DB.connect("sqlite3:#{path}")
            connection.scalar("SELECT count(*) FROM t").should eq(2)
            connection.close
            open_count = RefusedConnection.open_descriptor_count if round == 1
          end
          RefusedConnection.open_descriptor_count.should eq(open_count)
        end
      end
    {% end %}
  end
end
