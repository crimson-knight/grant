# Refusals the gate excuses because the last release makes them too: does C refuse them as well,
# run alone from Grant's rows and run in the whole workload?  refusals KIND SEED COUNT
require "./own_result"
require "./replace_gate"
require "./self_references"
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
      if alone.empty? && (shown[key] += 1) <= 2
        puts "--- #{kind} #{seed}: #{f.cause}; #{f.text}\n#{list[0..f.position].map { |sql| "  #{sql};" }.join("\n")}"
      end
    end
  end
rescue error
  puts "STOPPED #{kind} #{seed}: #{error.message}"
end
total.to_a.sort_by(&.last).reverse_each { |key, n| puts "TOTAL #{kind}\t#{n}\t#{key}" }
