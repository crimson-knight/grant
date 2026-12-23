# att SELF OTHER < scripts : runs each script with the first connection on
# engine SELF and the others, each in a process of its own, on engine OTHER.
# A script starts with "=== name"; its lines are
#   SQL                the first connection
#   p N SQL | t N | n N | r N | f N    prepare, step, run to the end, reset, finalize slot N
#   K> SQL             connection K (o, x) to p.db, or K>q SQL to q.db; K! closes it
#   close              closes the first connection
# Prints the script's name, then one answer a line.
{% begin %}
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/sqlite3/type"
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/sqlite3/flags"
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/sqlite3/engine"
require "{{ env("ENGINE_ROOT").id }}/src/grant/drivers/sqlite3/grant_engine"
require "{{ env("ENGINE_ROOT").id }}/spec/support/sqlite_engine/reference_library"
{% end %}
require "file_utils"

def handles : Int32
  File.directory?("/dev/fd") ? Dir.children("/dev/fd").size : 0
end
alias Eng = Grant::SQLite3::Engine
abort "wrong C library" unless SQLiteEngineReferenceLibrary.linked?

def engine(name) : Eng
  name == "c" ? Eng::LibSQLite3Engine.new.as(Eng) : Eng::GrantEngine.new.as(Eng)
end

def row_of(s) : String
  (0...s.column_count).join('|') { |c| s.column_type(c).null? ? "NULL" : s.column_text(c) }
end

def finish(db, s) : String
  rows = [] of String
  while (code = s.step) == Eng::ROW_CODE
    rows << row_of(s)
  end
  message = code == Eng::DONE_CODE ? "" : db.error_message
  s.reset
  rows = rows.first(6) + ["#{rows.size} rows #{rows.join(",").bytes.each_with_index.sum(0_u64) { |b, i| b.to_u64 * (i % 9973 + 1) }}"] if rows.size > 12
  "#{code} #{message} #{rows.join(' ')}"
end

def run(db, sql) : String
  code, s = db.prepare(sql)
  return "#{code} #{db.error_message}".tap { s.finalize_statement } unless code == Eng::OK_CODE
  answer = finish(db, s)
  s.finalize_statement
  answer
rescue error
  "EXCEPTION #{error.class} #{error.message}"
end

def serve : Nil
  db = nil.as(Eng::Database?)
  while line = STDIN.gets
    if line.starts_with?("open ")
      code, opened = engine(ARGV[1]).open(line[5..])
      db = opened
      puts code
    elsif line == "close"
      puts db.try(&.close)
      db = nil
    else
      puts run(db.not_nil!, line).gsub('\n', ' ')
    end
    STDOUT.flush
  end
end

if ARGV[0] == "serve"
  serve
  exit
end

class Other
  getter? open = false

  def initialize(engine : String)
    @process = Process.new(Process.executable_path.not_nil!, ["serve", engine], input: :pipe, output: :pipe, error: :inherit)
  end

  def ask(line : String) : String
    @process.input.puts line
    @process.input.flush
    @process.output.gets || "GONE"
  end

  def open(path : String)
    return if @open
    ask "open #{path}"
    @open = true
  end

  def close : String
    return "closed" unless @open
    @open = false
    ask "close"
  end
end

others = Hash(String, Other).new { |h, k| h[k] = Other.new(ARGV[1]) }
root = File.join(Dir.tempdir, "att#{Process.pid}")
judge = Eng::LibSQLite3Engine.new
script = [] of String
name = ""
number = 0
play = -> {
  unless name.empty?
    number += 1
    dir = File.join(root, number.to_s)
    FileUtils.mkdir_p(dir)
    puts "=== #{name}"
    descriptors = handles
    _, db = engine(ARGV[0]).open(File.join(dir, "main.db"))
    slots = {} of String => Eng::PreparedStatement
    closed = false
    script.each do |line|
      answer = begin
        case line
        when /\A([a-z])>([qm]?) (.*)/
          key, file, sql = $1, {"" => "p", "q" => "q", "m" => "main"}[$2], $3
          o = others[key + file]
          o.open(File.join(dir, "#{file}.db"))
          o.ask(sql)
        when /\A([a-z])!([qm]?)\z/ then others[$1 + {"" => "p", "q" => "q", "m" => "main"}[$2]].close
        when /\Ap (\d) (.*)/
          slots.delete($1).try &.finalize_statement
          code, s = db.prepare($2)
          if code == Eng::OK_CODE
            slots[$1] = s
            "prepared"
          else
            s.finalize_statement
            "#{code} #{db.error_message}"
          end
        when /\At (\d)/ then (s = slots[$1]?) ? ((c = s.step) == 100 ? "100 #{row_of(s)}" : c == 101 ? "101" : "#{c} #{db.error_message}") : "-"
        when /\An (\d)/ then (s = slots[$1]?) ? finish(db, s) : "-"
        when /\Ar (\d)/ then (s = slots[$1]?) ? s.reset.to_s : "-"
        when /\Af (\d)/ then (s = slots.delete($1)) ? s.finalize_statement.to_s : "-"
        when "close"
          c = db.close
          closed = true if c == 0
          c.to_s
        else run(db, line.gsub("DIR", dir))
        end
      rescue error
        "EXCEPTION #{error.class} #{error.message}"
      end
      puts "#{answer.gsub('\n', ' ').gsub(dir, "DIR")}\t<- #{line}"
    end
    slots.each_value &.finalize_statement
    begin
      db.close unless closed
    rescue error
      puts "EXCEPTION AT CLOSE #{error.class} #{error.message}"
    end
    left = handles - descriptors - others.size * 2
    # the pipes of others started in this script are the only descriptors that may stay
    puts "FDS #{left > 0 ? "left #{left}" : "ok"}"
    others.each { |k, o| r = o.open?; o.close if r }
    {"p", "q"}.each do |file|
      path = File.join(dir, "#{file}.db")
      next unless File.exists?(path)
      _, reader = judge.open(path)
      puts "FILE #{file} integrity #{run(reader, "PRAGMA integrity_check")}"
      {"t", "u", "v", "other"}.each { |t| puts "FILE #{file}.#{t} #{run(reader, "SELECT * FROM #{t} ORDER BY 1, 2")}" }
      reader.close
    end
    _, reader = judge.open(File.join(dir, "main.db"))
    puts "FILE main.z #{run(reader, "SELECT * FROM z ORDER BY 1")}"
    {"t", "u", "v"}.each { |t| puts "FILE main.#{t} #{run(reader, "SELECT * FROM #{t} ORDER BY 1, 2")}" } if name.starts_with?("files")
    puts "FILE main integrity #{run(reader, "PRAGMA integrity_check")}"
    reader.close
    FileUtils.rm_rf(dir)
    STDOUT.flush
  end
}
while line = STDIN.gets
  if line.starts_with?("=== ")
    play.call
    name = line[4..]
    script = [] of String
  elsif !line.blank?
    script << line
  end
end
play.call
others.each_value { |o| o.close }
FileUtils.rm_rf(root)
