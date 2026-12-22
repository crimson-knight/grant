# Compares Grant's SQLite engine with C SQLite 3.51.0 on generated workloads
# that mix REPLACE with DELETE triggers and foreign key actions
# (`ReplaceWorkload`): after every statement the error, its result code, the
# rows, the change counters, and C's integrity_check and foreign_key_check of
# both files are compared.
#
#   crystal-alpha run scripts/sqlite_engine_replace_differential.cr -- [COUNT] [SEED] [mixed|focused|upserts|cascades|selfrefs|children]
#
# The workloads are those of `ReplaceWorkload.statements` (mixed), `.focused`,
# `.upserts` or `.cascades`, or of `SelfReferenceWorkload` (selfrefs), which are
# judged by foreign_key_check too (`ForeignKeyTruth`), or of `ForeignKeyWorkload`
# (children: how the child rows of a parent row are found, #468).
#
# Workload number N runs on SEED + N, so `-- 1 SEED+N` repeats one. A workload
# that differs is reduced to a short script and printed. Exits 1 when any
# differs. The differences known by name (`ReplaceDifferential::Named`) are
# counted apart with their seeds, and so is a workload whose only difference is
# total_changes() after a statement that failed inside a foreign key action (#376)
# (`ReplaceDifferential.check`). Link the reference build of C SQLite
# (scripts/build_reference_sqlite.sh).
#
# What no kind of workload produces, so a clean run says nothing about it:
# - INSERT ... SELECT with ON CONFLICT clauses; DO UPDATE with WHERE or
#   `excluded`; a clause that takes a partial index by its WHERE;
# - more than two child tables, cascades over more than two tables, foreign keys
#   of several columns; temp and attached tables;
# - WAL, tables of several pages, a SELECT that is open during the write;
# - UPDATE that assigns from other columns, UPDATE FROM, SET with a subquery;
# - DELETE as a statement of its own, RETURNING, views with INSTEAD OF
#   triggers, UPDATE OF triggers;
# - AUTOINCREMENT, generated columns, STRICT, collations, DESC keys, and keys of
#   text, blobs or mixed types.
require "../spec/support/sqlite_engine/foreign_key_truth"
require "../spec/support/sqlite_engine/replace_workload"

unless SQLiteEngineReferenceLibrary.linked?
  abort SQLiteEngineReferenceLibrary.pending_reason("the REPLACE differential")
end

# How many differing workloads are reduced and printed.
PRINTED = 15

count = (ARGV[0]? || "2000").to_u32
seed = (ARGV[1]? || Random::Secure.rand(UInt32).to_s).to_u64
kind = ARGV[2]? || "mixed"
puts "seed #{seed}, #{count} #{kind} workloads, C SQLite #{SQLiteEngineReferenceLibrary.source_id}"
statement_count = 0_u64
error_count = 0_u64
unsound_count = 0_u64
seeds_by_name = {} of ReplaceDifferential::Named => Array(UInt64)
miscount_count = 0_u32
list_of_failures = [] of UInt64
untrue_count = 0_u32
count.times do |number|
  statements = ReplaceWorkload.of_kind(kind, seed + number)
  if kind == "selfrefs" && (fault = ForeignKeyTruth.check(statements))
    untrue_count += 1
    puts "\nseed #{seed + number}: #{fault}" if untrue_count <= PRINTED
  end
  result = ReplaceDifferential.run(statements)
  statement_count += statements.size
  error_count += result.error_count
  unsound_count += result.unsound_count
  if result.difference.try(&.starts_with?("total_changes()"))
    result = ReplaceDifferential.run(statements, compares_total_changes: false)
    miscount_count += 1 unless result.difference
  end
  result.list_of_named.uniq.each { |named| (seeds_by_name[named] ||= [] of UInt64) << seed + number }
  next unless result.difference
  list_of_failures << seed + number
  next if list_of_failures.size > PRINTED
  puts "\nseed #{seed + number}: #{ReplaceDifferential.run(ReplaceWorkload.reduced(statements), compares_total_changes: false).difference}"
end
puts "\n#{count} workloads, #{statement_count} statements, #{error_count} failed in C, " \
     "#{unsound_count} left both files refused by C's integrity_check, #{miscount_count} differ only in " \
     "total_changes() (#376), #{list_of_failures.size} workloads differ with no name"
seeds_by_name.each { |named, seeds| puts "#{named}: #{seeds.size} workloads, seeds #{seeds.join(", ")}" }
puts "differ: seeds #{list_of_failures.join(", ")}" unless list_of_failures.empty?
puts "#{untrue_count} workloads judged wrongly by foreign_key_check" if kind == "selfrefs"
exit 1 unless list_of_failures.empty? && untrue_count == 0
