# Refusals the gate excuses because the last release makes them too: does C refuse them as well,
# run alone from Grant's rows and run in the whole workload?  refusals KIND SEED COUNT
require "./own_result"
require "./replace_gate"
require "./self_references"
if ARGV[0] == "check"
  # The statements another version refused (its R lines), on this engine: in the whole workload, and
  # alone from the rows this engine has before it.
  STDIN.each_line do |line|
    next unless line.starts_with?("R\t")
    p = line.split('\t')
    list, position = SelfReferences.workload(p[1], p[2].to_u64), p[3].to_i
    error = nil.as(String?)
    fresh = ""
    ReplaceDifferential.with_pair do |pair|
      list[0..position].each { |sql| error = ReplaceDifferential.engine_step(pair, sql).first.outcome.error }
    end
    fresh = OwnResult.judging(list) { OwnResult.again(list, p[4].to_i, position, by: OwnResult::Judge::Engine) } unless error
    puts "H\t#{p[1..].join('\t')}\t#{error || "accepts"}#{" and leaves #{fresh}" unless fresh.empty?}"
  rescue problem
    puts "STOPPED #{line}: #{problem.message}"
  end
  exit
end
kind, first, count = ARGV[0], ARGV[1].to_u64, ARGV[2].to_u32
total = Hash(String, UInt32).new(0_u32)
shown = Hash(String, UInt32).new(0_u32)
count.times do |n|
  seed = first + n
  list = SelfReferences.workload(kind, seed)
  OwnResult.judging(list) do
    faults = OwnResult.wrong_refusals(list).select { |f| f.cause.in?(OwnResult::REFUSED_BEFORE, OwnResult::VALID_REFUSED, OwnResult::STOPPED_BEFORE, OwnResult::STORED_BEFORE) }
    faults.each do |f|
      started = f.position
      if f.statement.starts_with?(/COMMIT|RELEASE/)
        started = (0..f.position).to_a.reverse.find! { |i| list[i].starts_with?(/BEGIN|SAVEPOINT/) }
      end
      alone = OwnResult.again(list, started, f.position, by: OwnResult::Judge::C)
      old = false
      ReplaceDifferential.with_pair do |pair|
        list[0...started].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
        old = !pair.session.in_transaction? && !ReplaceGate.checks_of(pair.engine_path)[:violations].empty?
      end
      whole = [] of String?
      ReplaceDifferential.with_pair { |pair| list[0..f.position].each { |sql| whole << ReplaceDifferential.c_step(pair, sql).first.outcome.error } }
      form = "#{f.statement.split.first(f.statement.starts_with?("INSERT OR") ? 3 : 1).join(" ")}#{" upsert" if f.statement.includes?("DO UPDATE")}#{" with an old orphan" if old}#{" with a trigger" if list.any?(&.starts_with?("CREATE TRIGGER"))}"
      key = "C from Grant's rows: #{alone.empty? ? "accepts" : alone} | C in the workload: #{whole.last || "accepts"} | #{form}"
      total[key] += 1
      puts "R\t#{kind}\t#{seed}\t#{f.position}\t#{started}\t#{f.statement}\t#{f.cause}\t#{alone.presence || "accepts"}\t#{whole.last || "accepts"}\t#{form}"
      if alone.empty?
        # Grant's own rows before the statement (before BEGIN for a COMMIT), to run it on C again.
        ReplaceDifferential.with_pair do |pair|
          list[0...started].each { |sql| ReplaceDifferential.engine_step(pair, sql) }
          rows = {"t" => "", "c" => "rowid, ", "log" => "rowid, "}.compact_map do |table, id|
            found = SQLiteQueryOracle.engine_query(pair.session, "SELECT #{id}* FROM #{table}")
            {table, found.list_of_rows.map(&.map(&.to_s))} unless found.error
          end
          puts "B\t#{{kind: kind, seed: seed, before: list[0...started], open: pair.session.in_transaction?, defers: pair.session.defer_foreign_keys?, rows: rows, run: list[started..f.position]}.to_json}"
        end
      end
      if alone.empty? && (shown[key] += 1) <= 60
        puts "--- #{kind} #{seed}: #{f.cause}; #{f.text}\n#{list[0..f.position].map { |sql| "  #{sql};" }.join("\n")}"
      end
    end
  end
rescue error
  puts "STOPPED #{kind} #{seed}: #{error.message}"
end
total.to_a.sort_by(&.last).reverse_each { |key, n| puts "TOTAL #{kind}\t#{n}\t#{key}" }
