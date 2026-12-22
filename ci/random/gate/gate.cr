# Compares Grant's SQLite engine with C SQLite 3.51.0 on generated REPLACE
# workloads and decides by itself: exits 0 only when every difference has a
# cause `ReplaceGate` knows, and with another code otherwise.
#
#   gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades]
#
# Build it twice: linked to the pinned library (the program to run) and to the
# patched one (PATCHED_PROGRAM, which this program asks about each difference).
require "./replace_gate"

unless SQLiteEngineReferenceLibrary.linked?
  abort "link the pinned C SQLite 3.51.0, or its patched build"
end
if ARGV[0]? == "answer"
  puts ReplaceGate.answer(ReplaceWorkload.of_kind(ARGV[2]? || "mixed", ARGV[1].to_u64)).to_json
  exit 0
end

abort "usage: gate COUNT SEED PATCHED_PROGRAM [mixed|focused|upserts|cascades]" unless ARGV.size.in?(3..4) && ARGV[0].to_u32 > 0
count, seed, program = ARGV[0].to_u32, ARGV[1].to_u64, ARGV[2]
kind = ARGV[3]? || "mixed"
seeds_by_cause = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
seeds_by_name = Hash(String, Array(UInt64)).new { |hash, key| hash[key] = [] of UInt64 }
list_of_faults = [] of String
count.times do |number|
  current = seed + number
  statements = ReplaceWorkload.of_kind(kind, current)
  pinned = ReplaceGate.answer(statements)
  next if pinned.list_of_names.empty? && pinned.difference.nil?
  pinned.list_of_names.each { |name| seeds_by_name[name] << current }
  seeds_by_name["no name"] << current if pinned.difference
  patched = nil.as(ReplaceGate::Answer?)
  fault = nil.as(String?)
  causes = ReplaceGate.causes(pinned, -> { fault = ReplaceGate.fault_of_engine(statements) }) do
    patched = ReplaceGate.patched_answer(program, current, kind)
  end
  if causes
    causes.each { |cause| seeds_by_cause[cause] << current }
  else
    list_of_faults << "seed #{current}: pinned #{pinned.list_of_names} #{pinned.difference}\n  patched #{patched.try(&.list_of_names)} #{patched.try(&.difference)}\n  engine's file: #{fault || "sound, or not checked"}"
  end
end
puts "seed #{seed}, #{count} #{kind} workloads, #{list_of_faults.size} not explained"
seeds_by_cause.each { |cause, seeds| puts "#{cause}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
puts "the same workloads by the harness's names:"
seeds_by_name.each { |name, seeds| puts "  #{name}: #{seeds.size} workloads, seeds #{seeds.join(" ")}" }
list_of_faults.each { |fault| puts "NOT EXPLAINED #{fault}" }
exit list_of_faults.empty? ? 0 : 1
