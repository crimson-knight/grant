# One connection from the released driver, on Grant's own engine. Reads one statement per line and ends each answer with a mark.
require "./src/grant"
require "./src/adapter/sqlite/grant_engine"

DB.connect("sqlite3:#{ARGV[0]}") do |connection|
  puts "@@done"
  STDOUT.flush
  while line = STDIN.gets
    begin
      connection.query(line.lchop("@@names ")) do |result|
        puts Array.new(result.column_count) { |i| result.column_name(i) }.join("|") if line.starts_with?("@@names ")
        result.each { puts Array.new(result.column_count) { result.read.to_s }.join("|") }
      end
    rescue error
      puts "ERROR #{error.message}"
    end
    puts "@@done"
    STDOUT.flush
  end
end
