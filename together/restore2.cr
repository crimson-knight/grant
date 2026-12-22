# restore2.cr   Back up with `dump`, commit K times, restore the backup, while another connection stays open. Same tables, same order.
require "./src/grant"
{% if flag?(:c_library) %}
  require "./src/adapter/sqlite"
{% else %}
  require "./src/adapter/sqlite/grant_engine"
{% end %}

alias Connection = Grant::SQLite3::Connection
WAL = ARGV[1] == "wal"

def open(path) : Connection
  DB.connect("sqlite3:#{path}").as(Connection)
end

def rows(c, sql) : String
  c.query_all(sql, as: String).join(",")
rescue error
  "ERROR #{error.message}"
end

def attempt(c, sql) : String
  c.exec sql
  "ran"
rescue error
  "ERROR #{error.message}"
end

{"other kept open", "other kept open, first use of the statement", "all closed, then new", "the restored one itself"}.each do |who|
  (0..6).each do |commits|
    {"SELECT x FROM a", "INSERT INTO a VALUES ('later')", "INSERT INTO b VALUES ('later')", "DELETE FROM a WHERE x = 'keep'"}.each do |sql|
      folder = File.tempname("restore"); Dir.mkdir(folder)
      app, copy = "#{folder}/app.db", "#{folder}/copy.db"
      into, other = open(app), open(app)
      into.exec "PRAGMA journal_mode = WAL" if WAL
      into.exec "CREATE TABLE a(x TEXT)"
      into.exec "CREATE TABLE b(x TEXT)"
      into.exec "INSERT INTO a VALUES ('keep')"
      into.exec "INSERT INTO b VALUES ('keep')"
      backup = open(copy)
      into.dump(backup)
      backup.close
      commits.times { |i| into.exec "INSERT INTO a VALUES (?)", "bad#{i}" }
      rows(other, "SELECT x FROM a") unless who.includes?("first use")
      rows(other, "SELECT x || '' FROM a") # the other connection has seen the last commit
      backup = open(copy)
      backup.dump(into)
      backup.close
      if who.starts_with?("all closed")
        into.close; other.close
      end
      user = who.starts_with?("other") ? other : who.starts_with?("all") ? open(app) : into
      got = sql.starts_with?("SELECT") ? rows(user, sql) : attempt(user, sql)
      {into, other, user}.each { |c| c.close unless c.closed? } rescue nil
      a, b = "", ""
      DB.connect("sqlite3:#{app}") { |c| a = rows(c, "SELECT x FROM a ORDER BY rowid"); b = rows(c, "SELECT x FROM b ORDER BY rowid") }
      want = case sql
             when .starts_with?("SELECT")        then {"keep", "keep", "keep"}
             when .starts_with?("INSERT INTO a") then {"ran", "keep,later", "keep"}
             when .starts_with?("INSERT INTO b") then {"ran", "keep", "keep,later"}
             else                                     {"ran", "", "keep"}
             end
      puts "#{{got, a, b} == want ? "right" : "WRONG"} | #{who} | #{commits} commits | #{sql} | answer #{got} | a: #{a} | b: #{b}"
      puts "FILE #{app}"
      STDOUT.flush
    end
  end
end
