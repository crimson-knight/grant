# Compares Grant's SQLite engine with C SQLite 3.51.0 on generated REPLACE
# workloads and decides by itself. It exits 0 only when every difference has a
# cause `ReplaceGate` knows, the engine's own result has no fault (`OwnResult`)
# but those of an open issue that the last release has too, and any other is in
# `known_faults.txt`. A valid statement the engine refuses needs a cause read from
# that one statement (`OwnResult::REFUSALS`), whatever the last release does. A
# listed fault that is gone fails the run too, until its line is taken out. The
# sets `selfrefs` and `deferred` are judged without C's foreign key code
# (`SelfReferences`).
#
#   gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades|selfrefs|deferred|actions|differences|orphans|rebuild|numbers|forms]
#
# Build it twice: linked to the pinned library (the program to run) and to the
# patched one (PATCHED_PROGRAM, which this program asks about each difference).
# RELEASED names a third program, built from the last release (`released.cr`).
require "./known_faults"
require "./own_result"
require "./replace_gate"
require "./self_references"

unless SQLiteEngineReferenceLibrary.linked?
  abort "link the pinned C SQLite 3.51.0, or its patched build"
end
if ARGV[0]? == "answer"
  puts ReplaceGate.answer(Array(String).from_json(STDIN.gets_to_end)).to_json
  exit 0
end

if ARGV[0]? == "run"
  # The judge `OwnResult::Judge::Patched`: statements on a file.
  puts OwnResult.answers_of_c(ARGV[1], Array(String).from_json(STDIN.gets_to_end), with: ARGV[2]).to_json
  exit 0
end

abort "RELEASED names no program built from released.cr" unless ENV["RELEASED"]?.try { |path| File.exists?(path) }
abort "usage: gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades|selfrefs|deferred|actions|differences|orphans|rebuild|numbers|forms]" unless ARGV.size.in?(3..4) && ARGV[0].to_u32 > 0
count, seed, program = ARGV[0].to_u32, ARGV[1].to_u64, ARGV[2]
ENV["PATCHED"] = program
kind = ARGV[3]? || "mixed"
seeds_by_cause = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_name = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_own_fault = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
list_of_faults = [] of String
by_the_rows = kind.in?("selfrefs", "deferred")
orphans = named = stored_too = valid_refused = regressions = 0_u32

# The causes of what *pinned* says of *statements*, and what has none.
def causes_of(statements : Array(String), pinned : ReplaceGate::Answer, program : String) : {Array(String), String?}
  return {[] of String, nil} if pinned.list_of_names.empty? && pinned.difference.nil?
  patched = nil.as(ReplaceGate::Answer?)
  fault = nil.as(String?)
  found = ReplaceGate.causes(pinned, -> { fault = ReplaceGate.fault_of_engine(statements) }) { patched = ReplaceGate.patched_answer(program, statements) }
  return {found, nil} if found
  {[] of String, "pinned #{pinned.list_of_names} #{pinned.difference}\n  patched #{patched.try(&.list_of_names)} #{patched.try(&.difference)}\n  engine's file: #{fault || "sound, or not checked"}"}
end

# Every difference of *statements* from C, with its causes. After one that has
# none, the workload is compared again without that statement, so a listed fault
# never hides a later one. (The sets `selfrefs` and `deferred` stop at their
# first fault: `SelfReferences` judges a workload as a whole.)
def differences(statements : Array(String), pinned : ReplaceGate::Answer, program : String) : {Array(String), Array(String)}
  all_causes, list_of_unexplained = [] of String, [] of String
  loop do
    causes, unexplained = causes_of(statements, pinned, program)
    # A difference the engine makes on purpose is taken out of the workload, and
    # the rest must be explained without it.
    if unexplained && !(intended = OwnResult.judging(statements) { OwnResult.intended_differences(statements) }).empty?
      statements = OwnResult.without(statements, intended)
      causes, unexplained = causes_of(statements, ReplaceGate.answer(statements), program)
      causes.concat(intended.values)
    end
    all_causes.concat(causes)
    return {all_causes.uniq, list_of_unexplained} unless unexplained
    position = (0_u32...statements.size.to_u32).find { |last| causes_of(statements[0..last], ReplaceGate.answer(statements[0..last]), program)[1] } || raise "no first difference in #{unexplained}"
    list_of_unexplained << "#{unexplained}#{KnownFaults::AT}#{statements[position]}"
    statements = OwnResult.without_statement(statements, position)
    pinned = ReplaceGate.answer(statements)
  end
end

count.times do |number|
  current = seed + number
  statements = SelfReferences.workload(kind, current)
  causes = [] of String
  if by_the_rows
    wrong = SelfReferences.fault(statements)
    list_of_faults << "seed #{current}: #{wrong}" if wrong
  else
    pinned = ReplaceGate.answer(statements)
    pinned.list_of_names.each { |name| seeds_by_name[name] << current }
    seeds_by_name["no name"] << current if pinned.difference
    causes, list_of_unexplained = differences(statements, pinned, program)
    causes.each { |cause| seeds_by_cause[cause] << current }
    list_of_unexplained.each { |unexplained| list_of_faults << "seed #{current}: #{unexplained}" }
  end
  OwnResult.judging(statements) { OwnResult.faults(statements) }.each do |fault|
    name = fault.cause
    name += "; the last release: #{fault.stored_by_the_release? ? "the same" : fault.released.presence || "no such row"}" if !OwnResult::REFUSALS.includes?(fault.cause) && fault.cause != OwnResult::VALID_REFUSED && fault.position
    seeds_by_own_fault[name] << current
    if fault.cause.in?(OwnResult::VALID_REFUSED, OwnResult::NO_REASON)
      valid_refused += 1
    elsif fault.position && !OwnResult::REFUSALS.includes?(fault.cause)
      case fault.cause
      when OwnResult::OLD_ORPHAN then named += 1
      when OwnResult::STORED_TOO then stored_too += 1
      else                            orphans += 1
      end
      regressions += 1 unless fault.stored_by_the_release? || fault.cause == OwnResult::OLD_ORPHAN
    end
    next if fault.expected?
    list_of_faults << "seed #{current}, the engine's own result: #{fault.text}\n  cause: #{name}#{KnownFaults::AT}#{fault.statement}"
  end
rescue error
  # One workload the gate cannot judge is a finding, and the set goes on.
  list_of_faults << "seed #{seed + number}: the gate stopped: #{error.message}\n  #{error.backtrace.first(4).join("\n  ")}"
end
list_of_known, list_of_faults = list_of_faults.partition { |fault| KnownFaults.issue_of(KnownFaults::LIST, kind, fault) }
list_of_fixed = KnownFaults.fixed(KnownFaults::LIST, kind, seed...seed + count, list_of_known)
puts "seed #{seed}, #{count} #{kind} workloads, #{list_of_faults.size} not explained, #{list_of_known.size} of known_faults.txt"
list_of_fixed.each { |known| puts "fixed, take it out of known_faults.txt: #{known.issue} #{known.kind} #{known.seed}" }
puts "result: #{count} #{kind} workloads run, #{orphans} rows without a parent stored (and #{named} of #491, #{stored_too} the last release stores too without a name), #{valid_refused} valid statements refused, #{regressions} regressions against the last release"
seeds_by_cause.each { |cause, seeds| puts "#{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
puts "faults in the engine's own result, whatever C did:"
seeds_by_own_fault.each { |cause, seeds| puts "  #{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
seeds_by_own_fault.each { |name, seeds| puts "FORMS #{name}: #{seeds.size}\n#{KeyForms.summary(seeds)}" } if kind == "forms"
puts "the workloads that differ from C, by the harness's names:"
seeds_by_name.each { |name, seeds| puts "  #{name}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
list_of_faults.each { |fault| puts "NOT EXPLAINED #{fault}" }
exit list_of_faults.empty? && list_of_fixed.empty? ? 0 : 1
