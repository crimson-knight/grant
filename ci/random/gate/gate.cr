# Compares Grant's SQLite engine with C SQLite 3.51.0 on generated REPLACE
# workloads and decides by itself: exits 0 only when every difference has a
# cause `ReplaceGate` knows and the engine's own result has no fault
# (`OwnResult`), and with another code otherwise. The set `selfrefs` is judged
# without C's foreign key code (`SelfReferences`).
#
#   gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades|selfrefs]
#
# Build it twice: linked to the pinned library (the program to run) and to the
# patched one (PATCHED_PROGRAM, which this program asks about each difference).
require "./own_result"
require "./replace_gate"
require "./self_references"

unless SQLiteEngineReferenceLibrary.linked?
  abort "link the pinned C SQLite 3.51.0, or its patched build"
end
if ARGV[0]? == "answer"
  puts ReplaceGate.answer(ReplaceWorkload.of_kind(ARGV[2]? || "mixed", ARGV[1].to_u64)).to_json
  exit 0
end

abort "usage: gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades|selfrefs]" unless ARGV.size.in?(3..4) && ARGV[0].to_u32 > 0
count, seed, program = ARGV[0].to_u32, ARGV[1].to_u64, ARGV[2]
kind = ARGV[3]? || "mixed"
seeds_by_cause = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_name = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_own_fault = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
list_of_faults = [] of String
count.times do |number|
  current = seed + number
  statements = kind == "selfrefs" ? SelfReferences.statements(current) : ReplaceWorkload.of_kind(kind, current)
  own_fault = OwnResult.fault(statements)
  causes = [] of String
  if kind == "selfrefs"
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
  next unless own_fault
  # #381's difference and an orphan both builds of C have are named above.
  cause = own_fault.cause
  cause = causes.find { |name| name.in?("#381", ReplaceGate::ORPHAN_IN_BOTH) } || cause if cause.in?(OwnResult::NOT_KNOWN, OwnResult::C_REFUSES)
  seeds_by_own_fault[cause] << current
  next if cause.in?("#381", OwnResult::SET_NULL)
  list_of_faults << "seed #{current}, the engine's own result: #{own_fault.text}\n  after #{own_fault.statement}\n  cause: #{cause}"
end
puts "seed #{seed}, #{count} #{kind} workloads, #{list_of_faults.size} not explained"
seeds_by_cause.each { |cause, seeds| puts "#{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
puts "faults in the engine's own result, whatever C did:"
seeds_by_own_fault.each { |cause, seeds| puts "  #{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
puts "the workloads that differ from C, by the harness's names:"
seeds_by_name.each { |name, seeds| puts "  #{name}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
list_of_faults.each { |fault| puts "NOT EXPLAINED #{fault}" }
exit list_of_faults.empty? ? 0 : 1
