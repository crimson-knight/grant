{% skip_file unless (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}

require "../../../spec_helper"

# Opens a driver connection on *engine* to *location* (a file path or
# ":memory:").
private def dump_connection(location : String, engine : Symbol = GRANT_SQLITE_ENGINE) : Grant::SQLite3::Connection
  Grant.settings.sqlite_engine = engine
  uri = location == ":memory:" ? "sqlite3://%3Amemory%3A" : "sqlite3:#{location}"
  DB.connect(uri).as(Grant::SQLite3::Connection)
ensure
  Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
end

# Yields a folder for database files and removes it.
private def with_dump_folder(& : String ->)
  folder = File.tempname("grant_connection_dump")
  Dir.mkdir(folder)
  begin
    yield folder
  ensure
    FileUtils.rm_rf(folder)
  end
end

private def integrity_of(path : String) : String
  output = IO::Memory.new
  Process.run("/usr/bin/sqlite3", [path, "PRAGMA integrity_check; SELECT count(*) FROM people;"], output: output, error: output)
  output.to_s.strip
end

# Its table and `restored_others` change places, and so do its columns, in the
# database that is restored.
class RestoredNote < Grant::Base
  connection restored_notes
  table restored_notes

  column id : Int64, primary: true
  column title : String
  column body : String
end

describe "Grant::SQLite3::Connection#dump" do
  it "backs a database file up to another file" do
    with_dump_folder do |folder|
      source = dump_connection(File.join(folder, "source.db"))
      target = dump_connection(File.join(folder, "target.db"))
      begin
        source.exec "CREATE TABLE people (id INTEGER PRIMARY KEY AUTOINCREMENT, first_name TEXT, age INTEGER)"
        source.exec "CREATE INDEX index_people_on_age ON people(age)"
        source.exec "INSERT INTO people (first_name, age) VALUES ('Ada', 36), ('Brian', 40)"
        source.dump(target)
        target.query_all("SELECT first_name, age FROM people ORDER BY id", as: {String, Int64}).should eq([{"Ada", 36_i64}, {"Brian", 40_i64}])
        target.exec "INSERT INTO people (first_name, age) VALUES ('Cy', 5)"
        target.scalar("SELECT max(id) FROM people").should eq 3
      ensure
        source.close
        target.close
      end
      integrity_of(File.join(folder, "target.db")).should eq("ok\n3")
    end
  end

  it "dumps to an in-memory database, adds a row there and dumps back over the source" do
    with_dump_folder do |folder|
      source = dump_connection(File.join(folder, "source.db"))
      memory = dump_connection(":memory:")
      begin
        source.exec "CREATE TABLE people (id INTEGER PRIMARY KEY, first_name TEXT, age INTEGER)"
        source.exec "INSERT INTO people (first_name, age) VALUES ('Ada', 36)"
        source.dump(memory)
        memory.scalar("SELECT count(*) FROM people").should eq 1
        memory.exec "INSERT INTO people (first_name, age) VALUES ('Brian', 40)"
        memory.dump(source)
        source.scalar("SELECT count(*) FROM people").should eq 2
      ensure
        source.close
        memory.close
      end
      integrity_of(File.join(folder, "source.db")).should eq("ok\n2")
    end
  end

  it "dumps a database of many pages" do
    with_dump_folder do |folder|
      source = dump_connection(File.join(folder, "source.db"))
      memory = dump_connection(":memory:")
      begin
        source.exec "CREATE TABLE people (id INTEGER PRIMARY KEY, first_name TEXT, age INTEGER)"
        source.exec "BEGIN"
        20_000.times { |index| source.exec "INSERT INTO people (first_name, age) VALUES (?, ?)", "person #{index}", index }
        source.exec "COMMIT"
        source.dump(memory)
        memory.scalar("SELECT count(*) FROM people").should eq 20_000
        memory.scalar("SELECT first_name FROM people WHERE age = 19999").should eq "person 19999"
      ensure
        source.close
        memory.close
      end
    end
  end

  it "dumps between a connection on Grant's engine and one on the C library, either way" do
    with_dump_folder do |folder|
      [{:grant, :libsqlite3}, {:libsqlite3, :grant}].each do |source_engine, target_engine|
        path = File.join(folder, "#{source_engine}-to-#{target_engine}.db")
        source = dump_connection(":memory:", source_engine)
        target = dump_connection(path, target_engine)
        begin
          source.exec "CREATE TABLE people (id INTEGER PRIMARY KEY, first_name TEXT, age INTEGER)"
          source.exec "INSERT INTO people (first_name, age) VALUES ('Ada', 36), ('Brian', 40)"
          source.dump(target)
          target.scalar("SELECT count(*) FROM people").should eq 2
        ensure
          source.close
          target.close
        end
        integrity_of(path).should eq("ok\n2")
      end
    end
  end

  it "raises the target's message when the target has a transaction open" do
    with_dump_folder do |folder|
      source = dump_connection(":memory:")
      target = dump_connection(File.join(folder, "target.db"))
      begin
        source.exec "CREATE TABLE people (id INTEGER PRIMARY KEY, first_name TEXT, age INTEGER)"
        target.exec "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)"
        target.exec "BEGIN"
        target.exec "INSERT INTO notes (body) VALUES ('mine')"
        expect_raises(Grant::SQLite3::Exception, "destination database is in use") { source.dump(target) }
        target.exec "COMMIT"
        target.scalar("SELECT body FROM notes").should eq "mine"
      ensure
        source.close
        target.close
      end
    end
  end

  {:grant, :libsqlite3}.each do |engine|
    it "prepares the statements the target has cached again (#{engine})" do
      source = dump_connection(":memory:", engine)
      target = dump_connection(":memory:", engine)
      begin
        ["CREATE TABLE a(x)", "CREATE TABLE b(x)"].each { |sql| target.exec(sql) }
        ["CREATE TABLE b(x)", "CREATE TABLE a(x)", "INSERT INTO a VALUES ('new a')", "INSERT INTO b VALUES ('new b')"].each { |sql| source.exec(sql) }
        target.exec "INSERT INTO a VALUES (?)", "old a"
        target.query_all("SELECT x FROM a", as: String).should eq(["old a"])
        target.exec "DELETE FROM a WHERE x = ?", "old a"
        source.dump(target)
        target.query_all("SELECT x FROM a", as: String).should eq(["new a"])
        target.exec "INSERT INTO a VALUES (?)", "for a"
        target.exec "DELETE FROM a WHERE x = ?", "new b"
        target.query_all("SELECT x FROM a", as: String).should eq(["new a", "for a"])
        target.query_all("SELECT x FROM b", as: String).should eq(["new b"])
      ensure
        source.close
        target.close
      end
    end

    it "lets a model read and write its own table after a restore (#{engine})" do
      with_dump_folder do |folder|
        source = dump_connection(":memory:", engine)
        Grant::ConnectionRegistry.establish_connection(
          database: "restored_notes", adapter: Grant::Adapter::Sqlite, url: "sqlite3:#{File.join(folder, "target.db")}")
        # The model's own pool, so the restore goes into the connection that keeps its statements.
        adapter = RestoredNote.adapter
        begin
          Grant.settings.sqlite_engine = engine
          adapter.open do |target|
            target.exec "CREATE TABLE restored_notes(id INTEGER PRIMARY KEY, title TEXT, body TEXT)"
            target.exec "CREATE TABLE restored_others(id INTEGER PRIMARY KEY, title TEXT, body TEXT)"
          end
          RestoredNote.create!(title: "old title", body: "old body")
          note = RestoredNote.find!(1)
          note.update!(title: "older title")
          RestoredNote.where(title: "older title").to_a.size.should eq(1)
          source.exec "CREATE TABLE restored_others(id INTEGER PRIMARY KEY, title TEXT, body TEXT)"
          source.exec "CREATE TABLE restored_notes(id INTEGER PRIMARY KEY, body TEXT, title TEXT)"
          source.exec "INSERT INTO restored_others VALUES (1, 'other title', 'other body')"
          source.exec "INSERT INTO restored_notes(id, title, body) VALUES (1, 'new title', 'new body')"
          adapter.open { |target| source.dump(target.as(Grant::SQLite3::Connection)) }

          note = RestoredNote.find!(1)
          {note.title, note.body}.should eq({"new title", "new body"})
          note.update!(title: "newer title")
          RestoredNote.create!(title: "second title", body: "second body")
          RestoredNote.where(title: "newer title").to_a.map(&.body).should eq(["new body"])
          adapter.open do |target|
            target.query_all("SELECT title, body FROM restored_notes ORDER BY id", as: {String, String}).should eq(
              [{"newer title", "new body"}, {"second title", "second body"}])
            target.query_all("SELECT title, body FROM restored_others", as: {String, String}).should eq([{"other title", "other body"}])
          end
          note.destroy!
          adapter.open { |target| target.scalar("SELECT count(*) FROM restored_others").should eq(1) }
        ensure
          Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
          source.close
          Grant::ConnectionRegistry.clear_all
        end
      end
    end
  end

  {:grant, :libsqlite3}.each do |engine|
    {"delete", "wal"}.each do |mode|
      (0..3).each do |commits|
        it "restores under a pool of open connections, #{commits} commits after the copy (#{engine}, #{mode})" do
          with_dump_folder do |folder|
            copy = dump_connection(File.join(folder, "copy.db"), engine)
            Grant.settings.sqlite_engine = engine
            Grant::ConnectionRegistry.establish_connection(
              database: "restored_notes", adapter: Grant::Adapter::Sqlite, pool_size: 4, max_idle_pool_size: 4,
              url: "sqlite3:#{File.join(folder, "app.db")}?journal_mode=#{mode}")
            database = RestoredNote.adapter.database
            begin
              database.exec "CREATE TABLE restored_notes(id INTEGER PRIMARY KEY, title TEXT, body TEXT)"
              RestoredNote.create!(title: "kept", body: "0")
              list_of_connections = Array.new(4) { database.checkout }
              list_of_connections[0].as(Grant::SQLite3::Connection).dump(copy)
              commits.times { |index| list_of_connections[index].exec "UPDATE restored_notes SET body = ?", "later #{index}" }
              list_of_connections.each { |connection| connection.scalar("SELECT count(*) FROM restored_notes WHERE title = ?", "kept").should eq(1) }
              copy.dump(list_of_connections[0].as(Grant::SQLite3::Connection))
              list_of_connections.each_with_index do |connection, updates|
                connection.scalar("SELECT body FROM restored_notes WHERE title = ?", "kept").should eq(updates.to_s)
                connection.exec "UPDATE restored_notes SET body = body + 1"
              end
              list_of_connections.each(&.release)
              RestoredNote.find!(1).body.should eq("4")
              6.times { |index| RestoredNote.create!(title: "after #{index}", body: "x") }
              RestoredNote.where(body: "x").count.should eq(6)
              database.scalar("PRAGMA integrity_check").should eq("ok")
            ensure
              Grant.settings.sqlite_engine = GRANT_SQLITE_ENGINE
              copy.close
              Grant::ConnectionRegistry.clear_all
            end
          end
        end
      end
    end
  end
end
