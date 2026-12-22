# Runs each listed workload statement by statement on Grant alone and on C alone, each on its own
# file from start to end. C reads both files: rows, foreign_key_check, integrity_check.
require "./self_references"
def read(path : String)
  c = SQLiteQueryOracle::Connection.new(path)
  c.query("SELECT count(*) FROM sqlite_schema")
  integrity = c.query("PRAGMA integrity_check"); sound = integrity.error || integrity.list_of_rows.map(&.first.to_s).join(";")
  # By value and without indexes, so that a moved row is not taken for a new one.
  orphans = c.query("PRAGMA foreign_key_list(t)").list_of_rows.empty? ? [] of String : [] of String
  {"t" => "d", "c" => "x"}.each do |table, column|
    c.query("PRAGMA foreign_key_list(#{table})").list_of_rows.each do |key|
      child, parent, to = key[3], key[2], key[4] || "id"
      q = c.query("SELECT quote(#{child}) FROM #{table} NOT INDEXED WHERE #{child} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM #{parent} AS p NOT INDEXED WHERE p.#{to} = #{table}.#{child})")
      orphans << "#{table}: #{q.error}" if q.error
      q.list_of_rows.each { |row| orphans << "#{table}.#{child}=#{row.first}" }
    end
  end
  check = c.query("PRAGMA foreign_key_check").list_of_rows.map(&.map { |v| v.nil? ? "NULL" : v.to_s }.join("|"))
  rows = %w(t c).map { |t| "#{t}:" + c.query("SELECT * FROM #{t} NOT INDEXED").list_of_rows.map { |r| "(" + r.map { |v| v.nil? ? "NULL" : v.to_s }.join(",") + ")" }.join }.join(" ")
  c.close
  {sound, orphans.sort, check, rows}
end
STDIN.each_line do |line|
  next unless m = line.match(/\A(#\d+) (\w+) (\d+): /)
  list = SelfReferences.workload(m[2], m[3].to_u64)
  puts "=== #{m[1]} #{m[2]} #{m[3]}"
  fresh = [] of String; damage = [] of String; differs = nil
  ReplaceDifferential.with_pair do |pair|
    before = [] of String
    on = false
    list.each do |sql|
      c = ReplaceDifferential.c_step(pair, sql).first.outcome.error
      g = ReplaceDifferential.engine_step(pair, sql).first.outcome.error
      on = pair.session.foreign_keys?
      puts "  #{sql};"
      puts "      C #{c || "ok"} | Grant #{g || "ok"}" if c || g
      next if pair.session.in_transaction? || !pair.autocommit?
      ec, ee = read(pair.c_path), read(pair.engine_path)
      puts "      C     #{ec[3]} orphans #{ec[1]} #{ec[0] unless ec[0] == "ok"}\n      Grant #{ee[3]} orphans #{ee[1]} #{ee[0] unless ee[0] == "ok"}" if ec[3] != ee[3] || ec[1] != ee[1] || ec[0] != "ok" || c != g
      differs ||= sql if ec[3] != ee[3] || c != g
      damage << "#{sql}: #{ee[0]}" unless ee[0] == "ok"
      left = before.dup
      added = ee[1].reject { |o| (i = left.index(o)) ? (left.delete_at(i); true) : false }
      fresh << "#{sql}: #{added.join(",")}" if on && !added.empty?
      before = ee[1]
    end
    at_end = read(pair.engine_path)
    puts "  END C's foreign_key_check of Grant's file: #{at_end[2]}, integrity_check: #{at_end[0]}"
  end
  puts "  NEW ORPHANS #{fresh}" unless fresh.empty?
  puts "VERDICT\t#{m[2]} #{m[3]}\t#{m[1]}\t#{fresh.empty? ? "no new orphan" : "NEW ORPHAN"}\t#{damage.empty? ? "sound" : "DAMAGED"}"
end
