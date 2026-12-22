# restore3.cr   The same backup restored by C's shell (`.restore`), with Grant's connection closed or open; restore.cr's tables in another order.
require "./src/grant"
require "./src/adapter/sqlite/grant_engine"

WAL   = ARGV[1] == "wal"
SHELL = ENV["C_SHELL"]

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

{"closed", "open"}.each do |state|
  {true, false}.each do |other_order|
    (0..4).each do |commits|
      {"SELECT x FROM a", "INSERT INTO a VALUES ('later')", "DELETE FROM a"}.each do |sql|
        folder = File.tempname("restore"); Dir.mkdir(folder)
        app, copy = "#{folder}/app.db", "#{folder}/copy.db"
        {app => ["a", "b"], copy => other_order ? ["b", "a"] : ["a", "b"]}.each do |path, tables|
          DB.connect("sqlite3:#{path}") do |c|
            c.exec "PRAGMA journal_mode = WAL" if WAL
            tables.each { |t| c.exec "CREATE TABLE #{t}(x TEXT)" }
            tables.each { |t| c.exec "INSERT INTO #{t} VALUES (?)", path == app ? "old" : "good #{t}" }
          end
        end
        c = DB.connect("sqlite3:#{app}")
        commits.times { attempt(c, "INSERT INTO a VALUES ('bad')") }
        sql.starts_with?("SELECT") ? rows(c, sql) : attempt(c, sql)
        c.close if state == "closed"
        output = IO::Memory.new
        Process.run(SHELL, [app, ".restore '#{copy}'"], output: output, error: output)
        c = DB.connect("sqlite3:#{app}") if state == "closed"
        got = sql.starts_with?("SELECT") ? rows(c, sql) : attempt(c, sql)
        c.close
        a, b = "", ""
        DB.connect("sqlite3:#{app}") { |x| a = rows(x, "SELECT x FROM a ORDER BY rowid"); b = rows(x, "SELECT x FROM b ORDER BY rowid") }
        want = sql.starts_with?("SELECT") ? {"good a", "good a", "good b"} : sql.starts_with?("INSERT") ? {"ran", "good a,later", "good b"} : {"ran", "", "good b"}
        puts "#{{got, a, b} == want ? "right" : "WRONG"} | .restore by C, Grant #{state}, #{other_order ? "other" : "same"} order | #{commits} commits | #{sql} | answer #{got} #{output} | a: #{a} | b: #{b}"
        puts "FILE #{app}"
        STDOUT.flush
      end
    end
  end
end
