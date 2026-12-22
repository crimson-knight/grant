# Compares Grant's SQLite engine with C SQLite 3.51.0 on generated REPLACE
# workloads and decides by itself: exits 0 only when every difference has a
# cause `ReplaceGate` knows and the engine's own result has no fault
# (`OwnResult`) but those with an issue of their own that the last release has too, and with another code otherwise. The sets `selfrefs` and `deferred`
# are judged without C's foreign key code (`SelfReferences`).
#
#   gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades|selfrefs|deferred|actions|forms]
#
# Build it twice: linked to the pinned library (the program to run) and to the
# patched one (PATCHED_PROGRAM, which this program asks about each difference).
# RELEASED names a third program, built from the last release (`released.cr`).
require "./own_result"
require "./replace_gate"
require "./self_references"

unless SQLiteEngineReferenceLibrary.linked?
  abort "link the pinned C SQLite 3.51.0, or its patched build"
end
if ARGV[0]? == "answer"
  puts ReplaceGate.answer(SelfReferences.workload(ARGV[2]? || "mixed", ARGV[1].to_u64)).to_json
  exit 0
end

abort "RELEASED names no program built from released.cr" unless ENV["RELEASED"]?.try { |path| File.exists?(path) }
abort "usage: gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades|selfrefs|deferred|actions|forms]" unless ARGV.size.in?(3..4) && ARGV[0].to_u32 > 0
count, seed, program = ARGV[0].to_u32, ARGV[1].to_u64, ARGV[2]
kind = ARGV[3]? || "mixed"
seeds_by_cause = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_name = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_own_fault = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
list_of_faults = [] of String
by_the_rows = kind.in?("selfrefs", "deferred")
orphans = valid_refused = regressions = 0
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
    unless pinned.list_of_names.empty? && pinned.difference.nil?
      patched = nil.as(ReplaceGate::Answer?)
      fault = nil.as(String?)
      found = ReplaceGate.causes(pinned, -> { fault = ReplaceGate.fault_of_engine(statements) }) do
        patched = ReplaceGate.patched_answer(program, current, kind)
      end
      if found
        causes = found
        causes.each { |cause| seeds_by_cause[cause] << current }
      else
        list_of_faults << "seed #{current}: pinned #{pinned.list_of_names} #{pinned.difference}\n  patched #{patched.try(&.list_of_names)} #{patched.try(&.difference)}\n  engine's file: #{fault || "sound, or not checked"}"
      end
    end
  end
  OwnResult.faults(statements).each do |fault|
    # #381's difference is named above.
    is_381 = causes.includes?("#381") && fault.cause.in?(OwnResult::NOT_KNOWN, OwnResult::C_REFUSES) && fault.released != OwnResult::REFUSED
    name = is_381 ? "#381" : fault.cause
    name += "; the last release: #{fault.stored_by_the_release? ? "the same" : fault.released.presence || "no such row"}" if !fault.cause.in?(OwnResult::WRONG_IN_C, OwnResult::VALID_REFUSED, OwnResult::UNDECIDED) && fault.position >= 0
    seeds_by_own_fault[name] << current
    if fault.cause == OwnResult::VALID_REFUSED
      valid_refused += 1
    elsif fault.position >= 0 && !fault.cause.in?(OwnResult::WRONG_IN_C, OwnResult::UNDECIDED)
      orphans += 1
      regressions += 1 unless fault.stored_by_the_release?
    end
    next if is_381 || fault.expected?
    list_of_faults << "seed #{current}, the engine's own result: #{fault.text}\n  after #{fault.statement}\n  cause: #{name}"
  end
end
puts "seed #{seed}, #{count} #{kind} workloads, #{list_of_faults.size} not explained"
puts "result: #{count} #{kind} workloads run, #{orphans} rows without a parent stored, #{valid_refused} valid statements refused, #{regressions} regressions against the last release"
seeds_by_cause.each { |cause, seeds| puts "#{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
puts "faults in the engine's own result, whatever C did:"
seeds_by_own_fault.each { |cause, seeds| puts "  #{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
seeds_by_own_fault.each { |name, seeds| puts "FORMS #{name}: #{seeds.size}\n#{KeyForms.summary(seeds)}" } if kind == "forms"
puts "the workloads that differ from C, by the harness's names:"
seeds_by_name.each { |name, seeds| puts "  #{name}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
list_of_faults.each { |fault| puts "NOT EXPLAINED #{fault}" }
exit list_of_faults.empty? ? 0 : 1
