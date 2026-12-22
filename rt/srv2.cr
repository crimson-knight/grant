require "./src/grant"
require "./src/adapter/sqlite/grant_engine"
# stdin: NAME<TAB>SQL, one answer each, ended by a line "."; "open PATH?PARAMS" and "close" are commands
class Sink < Log::Backend
  def initialize
    super(Log::DispatchMode::Sync)
  end

  def write(entry : Log::Entry) : Nil
    STDOUT.puts "LOG #{entry.message}"
  end
end
Log.setup("grant.sqlite_engine", :info, Sink.new)
cs = {} of String => DB::Connection
STDIN.each_line do |line|
  name, sql = line.split('\t', 2)
  begin
    if sql.starts_with?("open ")
      cs[name] = DB.connect("sqlite3:#{sql[5..]}")
    elsif sql == "epoch"
      session = cs[name].as(Grant::SQLite3::Connection).engine_database.as(Grant::SQLite3::Engine::GrantEngine::Database).session
      list = [] of String
      session.list_of_attached.each { |(_, database)| list << "epoch #{database.index_readings.epoch}, schema version #{database.header.try(&.schema_cookie)}" }
      puts "  #{list.join("; ")}"
    elsif sql == "close"
      cs.delete(name).try(&.close)
    else
      cs[name].query(sql) { |r| r.each { puts "  " + Array.new(r.column_count) { r.read.to_s }.join("|").gsub('\n', ' ') } }
    end
  rescue e
    puts "  ERROR #{e.message.to_s.gsub('\n', ' ')}"
  end
  puts "."
  STDOUT.flush
end
