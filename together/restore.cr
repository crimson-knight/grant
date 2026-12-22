# restore.cr   A restore (`dump`) into a file that has open connections: what do statements that ran before do afterward? Tables a and b are made in another order in each file.
require "./src/grant"
{% if flag?(:c_library) %}
  require "./src/adapter/sqlite"
{% else %}
  require "./src/adapter/sqlite/grant_engine"
{% end %}

WAL = ARGV[1] == "wal"

def fill(path : String, tables : Array(String), rows : Hash(String, Array(String)), indexed : Bool)
  DB.connect("sqlite3:#{path}") do |c|
    c.exec "PRAGMA journal_mode = WAL" if WAL
    tables.each { |t| c.exec "CREATE TABLE #{t}(x TEXT)" }
    tables.each { |t| c.exec "CREATE INDEX i#{t} ON #{t}(x)" } if indexed
    rows.each { |t, list| list.each { |x| c.exec "INSERT INTO #{t} VALUES (?)", x } }
  end
end

def rows(c, sql) : String
  c.query_all(sql, as: String).join(",")
rescue error
  "ERROR #{error.message}"
end

def attempt(c, sql)
  c.exec sql
  "ran"
rescue error
  "ERROR #{error.message}"
end

SAMPLES = {
  "SELECT x FROM a ORDER BY x"   => {"a1,a2", "a1,a2", "b1"},
  "INSERT INTO a VALUES ('new')" => {"ran", "a1,a2,new", "b1"},
  "UPDATE a SET x = x || '!'"    => {"ran", "a1!,a2!", "b1"},
  "DELETE FROM a"                => {"ran", "", "b1"},
  "DELETE FROM a WHERE x = 'b1'" => {"ran", "a1,a2", "b1"},
}

[false, true].each do |indexed|
  {"the connection restored into", "another connection to the file", "new connection, all closed before", "new connection, all closed after", "the restoring one closed, another kept", "the same connection, statement never run before"}.each do |who|
    SAMPLES.each do |sql, want|
      folder = File.tempname("restore"); Dir.mkdir(folder)
      app, copy = "#{folder}/app.db", "#{folder}/copy.db"
      fill(app, ["a", "b"], {"a" => ["old"], "b" => ["old"]}, indexed)
      fill(copy, ["b", "a"], {"a" => ["a1", "a2"], "b" => ["b1"]}, indexed)
      into = DB.connect("sqlite3:#{app}").as(Grant::SQLite3::Connection)
      other = DB.connect("sqlite3:#{app}").as(Grant::SQLite3::Connection)
      source = DB.connect("sqlite3:#{copy}").as(Grant::SQLite3::Connection)
      unless who.ends_with?("never run before")
        {into, other}.each { |c| sql.starts_with?("SELECT") ? rows(c, sql) : attempt(c, sql) }
      end
      other.close if who.ends_with?("closed before")
      source.dump(into)
      source.close
      user = case who
             when .starts_with?("another"), .ends_with?("another kept") then other
             when .starts_with?("new")                                  then DB.connect("sqlite3:#{app}").as(Grant::SQLite3::Connection)
             else                                                            into
             end
      into.close if who.starts_with?("new") || who.starts_with?("the restoring")
      other.close if who.ends_with?("closed after")
      got = sql.starts_with?("SELECT") ? rows(user, sql) : attempt(user, sql)
      {into, other, user}.each { |c| c.close unless c.closed? } rescue nil
      a, b = "", ""
      DB.connect("sqlite3:#{app}") { |c| a = rows(c, "SELECT x FROM a NOT INDEXED ORDER BY rowid"); b = rows(c, "SELECT x FROM b NOT INDEXED ORDER BY rowid") }
      puts "#{{got, a, b} == want ? "right" : "WRONG"} | #{who} | #{indexed ? "indexed" : "plain"} | #{sql} | answer #{got} | a: #{a} | b: #{b}"
      puts "FILE #{app}"
      STDOUT.flush
    end
  end
end
