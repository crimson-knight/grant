#!/usr/bin/ruby
# Proves a Grant app links no C SQLite library and runs every statement on
# Grant's own engine when it requires `grant/adapter/sqlite/grant_engine`
# (no build flags), or when it is built with -Dgrant_without_libsqlite3.
#
# Builds the default app workload three ways with $CRYSTAL (default
# crystal-alpha) and counts libsqlite3 in each binary: `otool -L` (macOS) or
# `ldd` (Linux) for the linked library, `nm` for its symbols (sqlite3_open_v2,
# sqlite3_step and the like). The two engine builds must show 0 and 0, run to
# the end and report `sqlite_engine: grant`; the control build
# (`grant/adapter/sqlite`, no flag) must show libsqlite3 and report
# `sqlite_engine: libsqlite3`, so the check is known to be able to fail.
#
# A fourth build is the C-only path an app gets from `grant/adapter/sqlite`
# alone (scripts/linkage/c_only_schema_probe.cr): it must link libsqlite3,
# compile none of the engine (no `Grant::SQLiteEngine` symbol beyond what
# grant/schema/sqlite_stored_sql reads the stored CREATE statements with:
# ENGINE_PARTS_THE_SCHEMA_READS), run its schema work on a database file, and
# refuse `sqlite_engine = :grant`, naming the require. The two engine builds
# must show engine symbols, so this count is known to be able to fail as well.
#
#   /usr/bin/ruby scripts/check_sqlite3_linkage.rb
require "open3"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
CRYSTAL = ENV.fetch("CRYSTAL", "crystal-alpha")
LIBRARY_LISTER = RUBY_PLATFORM.include?("darwin") ? %w[otool -L] : %w[ldd]
DEFAULT_PROBE = "scripts/linkage/default_app_probe.cr"
GRANT_ENGINE_PROBE = "scripts/linkage/grant_engine_app_probe.cr"
C_ONLY_PROBE = "scripts/linkage/c_only_schema_probe.cr"

Build = Struct.new(:name, :probe, :flags, :expect_libsqlite3, :expected_lines, :engine_left_out) do
  def initialize(name, probe, flags, expect_libsqlite3, expected_lines = [], engine_left_out = false)
    super
  end
end

# Lines the C-only probe prints when every step ran as an app expects.
C_ONLY_LINES = [
  "partial where: deleted_at IS NULL",
  "after changes: c_only_pets_by_pet_name",
  "dump names the table: true",
  "dump names the index: true",
  "seed ran: true",
  "advisory lock taken: true",
  %(grant engine refused: sqlite_engine :grant needs Grant's own SQLite engine: require "grant/adapter/sqlite/grant_engine"),
  "sqlite_engine after the grant request: libsqlite3",
]

# Lines a build without the C engine prints: it refuses :libsqlite3 and keeps :grant.
NO_C_ENGINE_LINES = [
  %(libsqlite3 engine refused: sqlite_engine :libsqlite3 needs the C SQLite engine: require "grant/adapter/sqlite" ) +
    %{(or "grant/adapter/sqlite/libsqlite3"), in a program built without -Dgrant_without_libsqlite3},
  "sqlite_engine after the libsqlite3 request: grant",
]

# Lines the control build prints: :libsqlite3 is accepted and kept.
CONTROL_LINES = [
  "libsqlite3 engine: accepted",
  "sqlite_engine after the libsqlite3 request: libsqlite3",
]

BUILDS = [
  Build.new("grant_engine require, no flags", GRANT_ENGINE_PROBE, [], false, NO_C_ENGINE_LINES),
  Build.new("-Dgrant_without_libsqlite3", DEFAULT_PROBE, ["-Dgrant_without_libsqlite3"], false, NO_C_ENGINE_LINES),
  Build.new("control (libsqlite3)", DEFAULT_PROBE, [], true, CONTROL_LINES),
  Build.new("C only (grant/adapter/sqlite)", C_ONLY_PROBE, [], true, C_ONLY_LINES, true),
]
# The tokenizer, the parser, and the error classes of errors.cr, which the
# parser requires. They read text only: no file, page, query or database. A new
# name here is one more part of the engine in every app on the C library, so it
# needs a reason in the pull request.
ENGINE_ERRORS = File.read(File.join(ROOT, "src/grant/sqlite_engine/errors.cr")).scan(/^  class (\w+)/).flatten.freeze
abort "no error class found in src/grant/sqlite_engine/errors.cr" if ENGINE_ERRORS.empty?
ENGINE_PARTS_THE_SCHEMA_READS = (%w[TextScan CreateStatement SQL] + ENGINE_ERRORS).freeze
# A symbol of the engine itself (its pager, queries, database).
ENGINE_SYMBOL = /SQLiteEngine::(?!(?:#{ENGINE_PARTS_THE_SCHEMA_READS.join("|")})\b)/
SQLITE_SYMBOL = /\s_?sqlite3_(open_v2|prepare_v2|step|finalize|libversion)(@.*)?$/

def count_matches(command, pattern)
  output, status = Open3.capture2e(*command)
  abort "#{command.join(" ")} failed:\n#{output}" unless status.success?
  output.lines.count { |line| line.match?(pattern) }
end

failures = []
Dir.mktmpdir("grant-linkage") do |dir|
  BUILDS.each_with_index do |build, index|
    binary = File.join(dir, "default_app_probe_#{index}")
    output, status = Open3.capture2e(CRYSTAL, "build", *build.flags, "-o", binary, File.join(ROOT, build.probe), chdir: ROOT)
    unless status.success?
      failures << "#{build.name}: build failed\n#{output}"
      next
    end
    linked = count_matches(LIBRARY_LISTER + [binary], /libsqlite3/)
    symbols = count_matches(["nm", binary], SQLITE_SYMBOL)
    shows_libsqlite3 = linked > 0 || symbols > 0
    puts format("%-32s linked libsqlite3: %d   libsqlite3 symbols: %d", build.name, linked, symbols)
    if shows_libsqlite3 != build.expect_libsqlite3
      failures << "#{build.name}: expected #{build.expect_libsqlite3 ? "libsqlite3" : "no libsqlite3"}"
    end
    if build.engine_left_out || !build.expect_libsqlite3
      engine_symbols = count_matches(["nm", binary], ENGINE_SYMBOL)
      puts format("%-32s engine symbols: %d", build.name, engine_symbols)
      if build.engine_left_out
        failures << "#{build.name}: #{engine_symbols} symbols of Grant's engine compiled in" if engine_symbols > 0
      elsif engine_symbols.zero?
        failures << "#{build.name}: no symbol of Grant's engine found, so the count cannot tell the engine from its parser"
      end
    end
    run_output, run_status = Open3.capture2e(binary, File.join(dir, "c_only_#{index}.sqlite3"))
    build.expected_lines.each do |line|
      failures << "#{build.name}: expected the line #{line.inspect}\n#{run_output}" unless run_output.lines.map(&:chomp).include?(line)
    end
    failures << "#{build.name}: exited #{run_status.exitstatus}\n#{run_output}" unless run_status.success?
    expected_engine = build.expect_libsqlite3 ? "libsqlite3" : "grant"
    unless run_output.include?("sqlite_engine: #{expected_engine}")
      failures << "#{build.name}: expected sqlite_engine: #{expected_engine}"
    end
    File.write(File.join(ENV["LINKAGE_OUTPUT_DIR"], "#{File.basename(binary)}.txt"), run_output) if ENV["LINKAGE_OUTPUT_DIR"]
  end
end

if failures.empty?
  puts "libsqlite3-free: OK"
else
  puts failures
  exit 1
end
