# Compares Grant's SQLite engine with C SQLite 3.51.0 on generated upserts
# that read the refused row through `excluded` (`UpsertWorkload`): after every
# statement the error, its result code, the rows, the change counters and both
# files are compared (`ReplaceDifferential.run`).
#
#   crystal-alpha run scripts/sqlite_engine_upsert_differential.cr -- [COUNT] [SEED]
#
# Workload number N runs on SEED + N, so `-- 1 SEED+N` repeats one. A workload
# that differs is reduced to a short script and printed, unless it is the named
# difference of a REAL column beside a VIRTUAL one (#382), which is counted.
# Exits 1 when any other differs. Link the reference build of C SQLite
# (scripts/build_reference_sqlite.sh).
require "../spec/support/sqlite_engine/replace_workload"
require "../spec/support/sqlite_engine/upsert_workload"

unless SQLiteEngineReferenceLibrary.linked?
  abort SQLiteEngineReferenceLibrary.pending_reason("the upsert differential")
end

# How many differing workloads are reduced and printed.
PRINTED = 15

count = (ARGV[0]? || "2000").to_u32
seed = (ARGV[1]? || Random::Secure.rand(UInt32).to_s).to_u64
puts "seed #{seed}, #{count} workloads, C SQLite #{SQLiteEngineReferenceLibrary.source_id}"
statement_count = 0_u64
error_count = 0_u64
named_count = 0_u32
list_of_failures = [] of UInt64
count.times do |number|
  statements = UpsertWorkload.statements(seed + number)
  result = ReplaceDifferential.run(statements)
  statement_count += statements.size
  error_count += result.error_count
  difference = result.difference
  next if difference.nil? && result.list_of_named.empty?
  if difference && UpsertWorkload.real_kept_as_integer?(statements, difference)
    named_count += 1
    next
  end
  list_of_failures << seed + number
  next if list_of_failures.size > PRINTED
  puts "\nseed #{seed + number}: #{result.list_of_named.join(", ")} #{ReplaceDifferential.run(ReplaceWorkload.reduced(statements)).difference}"
end
puts "\n#{count} workloads, #{statement_count} statements, #{error_count} failed in C, #{named_count} hold C's integer for a REAL (#382), #{list_of_failures.size} workloads differ"
puts "differ: seeds #{list_of_failures.join(", ")}" unless list_of_failures.empty?
exit 1 unless list_of_failures.empty?
