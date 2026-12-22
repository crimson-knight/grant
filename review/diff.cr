# diff FILE : scenarios. C builds the file(s); then C and Grant each run the @test lines on their own copy.
require "../spec/support/sqlite_engine/write_oracle"
require "../spec/support/sqlite_engine/reference_library"
abort "wrong C library" unless SQLiteEngineReferenceLibrary.linked?
alias Q = SQLiteQueryOracle
def show(o) : Array(String)
  l = o.list_of_rows.map { |r| Q.row_token(r) }
  l << "ERR #{o.error}" if o.error
  l
end
def grant(s, sql) : Array(String)
  rows = [] of String
  s.begin_statement_read
  begin
    q = s.prepare(sql)
    while q.step; rows << Q.row_token(q.row); end
  rescue e : Grant::SQLiteEngine::SQLError
    rows << "ERR #{e.message}"
  rescue e : Grant::SQLiteEngine::UnsupportedSQL
    rows << "UNSUPPORTED #{e.message}"
  ensure
    s.end_statement_read
  end
  rows
end
def dump(path) : Array(String)
  c = Q::Connection.new(path); l = [] of String
  l << "ic " + show(c.query("PRAGMA integrity_check")).sort.first(6).join(";")
  l << "enc " + show(c.query("PRAGMA encoding")).join; l << "sql " + show(c.query("SELECT type,name,tbl_name,sql FROM sqlite_schema ORDER BY 1,2")).join(";")
  l << "ix " + show(c.query("SELECT name FROM sqlite_schema WHERE type='index' AND sql IS NOT NULL ORDER BY 1")).join(";")
  l.insert 1, "fk " + show(c.query("PRAGMA foreign_key_check")).sort.first(6).join(";")
  c.query("SELECT name FROM sqlite_schema WHERE type='table' ORDER BY 1").list_of_rows.each do |r|
    l << "T #{r[0]} " + show(c.query("SELECT * FROM \"#{r[0]}\" NOT INDEXED")).sort.join(" ; ")
  end
  c.close; l
end
W = File.join(ENV["TMPDIR"], "d#{Process.pid}"); Dir.mkdir_p(W)
def run(name : String, setup : Array(String), aux : Array(String), test : Array(String)) : Nil
  return if name.empty?
  FileUtils.rm_rf(W); Dir.mkdir_p(W)
  {"c.db" => setup, "a.db" => aux}.each do |f, l|
    next if l.empty?
    if l.first == "--grant"
      made = SQLiteWriteOracle::Pair.open_session(File.join(W, f))
      l.skip(1).each { |s| e = grant(made, s).find(&.starts_with?(/ERR|UNSUPPORTED/)); puts "SETUP\t#{name}\t#{s}\t#{e}" if e }
      made.database.close
    else
      c = Q::Connection.new(File.join(W, f))
      l.each { |s| e = c.query(s).error; puts "SETUP\t#{name}\t#{s}\t#{e}" if e }
      c.close
    end
    FileUtils.cp(File.join(W, f), File.join(W, "g" + f))
  end
  c = Q::Connection.new(File.join(W, "c.db")); g = SQLiteWriteOracle::Pair.open_session(File.join(W, "gc.db"))
  unless aux.empty?
    c.query("ATTACH '#{File.join(W, "a.db")}' AS aux"); grant(g, "ATTACH '#{File.join(W, "ga.db")}' AS aux")
  end
  test.each_with_index do |given, i|
    s = given.gsub("@NEW@", File.join(W, "gn.db")); given = given.gsub("@NEW@", File.join(W, "n.db"))
    a = show(c.query(given))
    b = begin
      grant(g, s)
    rescue e
      ["EXC #{e.class} #{e.message}"]
    end
    status = a == b ? "same" : a.sort == b.sort ? "order" : a == ["t:\"ok\""] ? "FALSE" : b == ["t:\"ok\""] ? "MISSED" : b.any?(&.starts_with?("ERR")) && !a.any?(&.starts_with?("ERR")) ? "REFUSED" : "DIFF"
    puts "S\t#{name}\t#{i}\t#{status}\t#{s}#{status.in?("same", "order") ? "" : "\tC #{a.first(8)}\tG #{b.first(8)}"}"
  end
  c.close
  begin; g.database.close; rescue e; puts "CLOSE #{name} #{e.message}"; end
  {"c.db" => setup, "a.db" => aux, "n.db" => ["x"]}.each do |f, l|
    next if l.empty?
    here = {f, "g" + f}.map { |x| File.exists?(File.join(W, x)) && File.size(File.join(W, x)) > 0 }
    next if here == {false, false}
    a = dump(File.join(W, f)); b = dump(File.join(W, "g" + f))
    status = a == b ? "same" : a[0] == "ic t:\"ok\"" && b[0] != a[0] ? "DAMAGE" : a[1] == "fk " && b[1] != a[1] ? "ORPHAN" : "ROWS"
    puts "S\t#{name}\tend #{f}\t#{status}\tfile#{status == "same" ? "" : "\tC #{(a - b).map(&.[0, 400])}\tG #{(b - a).map(&.[0, 400])}"}"
  end
rescue e
  puts "EXCEPTION\t#{name}\t#{e.class} #{e.message}"
end
name = ""; setup = [] of String; aux = [] of String; test = [] of String; into = setup
File.each_line(ARGV[0]) do |l|
  if l.starts_with?("=== ")
    run(name, setup, aux, test); name = l[4..]; setup = [] of String; aux = [] of String; test = [] of String; into = setup
  elsif l == "@aux"
    into = aux
  elsif l == "@test"
    into = test
  elsif !l.blank?
    into << l
  end
end
run(name, setup, aux, test)
