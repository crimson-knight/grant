# Runs SQLite's own tests on C SQLite 3.51.0 and on Grant's engine and
# compares the two after every statement (issue #371).
# scripts/sqlite_engine_public_tests.sh fetches the pinned suite, builds the
# pinned C library and runs this; the comparison is
# spec/support/sqlite_engine/public_tests.cr.
#
#   sqlite_engine_public_tests run SUITE.jsonl KNOWN.yml WORKERS REPORT_DIR [FILE.test...]
#
# Fails when a difference is not in KNOWN.yml under its issue, when a
# statement KNOWN.yml does not list is refused as unsupported, or when a file
# does not finish. REPORT_DIR gets summary.txt, differences.txt,
# refused.txt, unreproduced.txt and keys.txt (each difference's key for
# KNOWN.yml).
require "../spec/support/sqlite_engine/public_tests"
require "../spec/support/sqlite_engine/reference_library"

module SQLitePublicTests
  FILE_TIME_LIMIT = 20.minutes
  # How many statements of one file may end the process before the rest of the
  # file is given up.
  FATAL_STATEMENTS = 5

  # One .test file, in a process of its own: a crash or a hang costs that
  # file only.
  class FileProcess
    getter file : String

    def initialize(@file : String, @suite : String, @directory : String)
      @output = File.join(@directory, "#{@file}.json")
    end

    # The file's report, or what kept it from finishing. A statement that ends
    # the process is a difference: the file runs again without giving it to the
    # engine.
    def run : Report | String
      list_of_fatal_positions = [] of String
      loop do
        result = run_once(list_of_fatal_positions)
        return result unless result.is_a?(String) && result.starts_with?("ended with")
        position = File.exists?("#{@output}.position") ? File.read("#{@output}.position") : ""
        return result if position.empty? || list_of_fatal_positions.includes?(position) || list_of_fatal_positions.size == FATAL_STATEMENTS
        list_of_fatal_positions << position
      end
    ensure
      File.delete?("#{@output}.position")
    end

    private def run_once(list_of_fatal_positions : Array(String)) : Report | String
      errors = IO::Memory.new
      process = Process.new(Process.executable_path || PROGRAM_NAME,
        ["file", @suite, @file, File.join(@directory, "work", @file), @output] + list_of_fatal_positions,
        output: errors, error: errors)
      finished = Channel(Process::Status).new(1)
      spawn { finished.send(process.wait) }
      select
      when status = finished.receive
        return "ended with #{status}: #{errors.to_s.scrub[0, 2000]}" unless status.success?
        report = Report.from_json(File.read(@output))
        File.delete(@output)
        report
      when timeout(FILE_TIME_LIMIT)
        process.terminate(graceful: false)
        "did not finish in #{FILE_TIME_LIMIT.total_minutes.to_i} minutes"
      end
    end
  end

  class SuiteRun
    @report = Report.new
    @list_of_unfinished = [] of String

    def initialize(@suite : String, @known : KnownDifferences, @workers : UInt32, @directory : String, @list_of_wanted_files : Array(String))
    end

    # True when the run found nothing new.
    def perform : Bool
      started = Time.instant
      Dir.mkdir_p(@directory)
      files = list_of_files
      run_files(files)
      FileUtils.rm_rf(File.join(@directory, "work"))
      failures = @known.failures(@report) + @list_of_unfinished
      failures << "no statement ran" unless @report.counts["statements"]?
      write_details
      summary = summary(files, (Time.instant - started).total_seconds, failures)
      File.write(File.join(@directory, "summary.txt"), summary)
      STDOUT << summary
      failures.empty?
    end

    # Slowest first, so that the workers end together.
    private def list_of_files : Array(String)
      sizes = Hash(String, UInt32).new(0_u32)
      File.each_line(@suite) { |line| sizes[Record.from_json(line).file] += 1 }
      files = sizes.keys.sort_by! { |file| {0_i64 - sizes[file], file} }
      return files if @list_of_wanted_files.empty?
      missing = @list_of_wanted_files - files
      abort "not in the suite: #{missing.join(", ")}" unless missing.empty?
      files & @list_of_wanted_files
    end

    private def run_files(files : Array(String)) : Nil
      waiting = files.dup
      results = Channel({String, Report | String}).new
      @workers.times do
        spawn do
          while file = waiting.shift?
            results.send({file, FileProcess.new(file, @suite, @directory).run})
          end
        end
      end
      files.size.times do
        file, result = results.receive
        if result.is_a?(Report)
          @report.merge(result)
          STDOUT.puts "#{file}: #{result.counts["statements"]? || 0} statements, #{result.list_of_differences.size} differences"
        else
          @list_of_unfinished << "#{file} #{result}"
          STDOUT.puts "#{file} #{result}"
        end
        STDOUT.flush
      end
      @report.list_of_differences.sort_by!(&.position)
      @report.list_of_refusals.sort_by!(&.position)
    end

    private def write_details : Nil
      File.open(File.join(@directory, "differences.txt"), "w") do |io|
        @report.list_of_differences.each do |difference|
          issue = @known.issue_of(difference)
          io << (issue ? "##{issue}" : "NEW") << ' ' << difference.key << "\n  " << difference.sql << "\n  " << difference.detail << '\n'
          io << "  statements since the database was opened (the last #{FileRun::STATEMENTS_KEPT}):\n"
          difference.list_of_statements.each { |sql| io << "    " << sql << '\n' }
          io << '\n'
        end
      end
      File.write(File.join(@directory, "keys.txt"), @report.list_of_differences.map { |difference| "#{@known.issue_of(difference) || "NEW"}\t#{difference.key}\n" }.join)
      File.open(File.join(@directory, "refused.txt"), "w") do |io|
        @report.list_of_refusals.each { |refusal| io << refusal.construct << '\t' << refusal.position << '\t' << refusal.sql.inspect << "\tC: " << (refusal.c_error || "ok") << '\n' }
      end
      File.write(File.join(@directory, "unreproduced.txt"), @report.list_of_unreproduced_results.map { |line| "#{line}\n" }.join)
    end

    private def summary(files : Array(String), seconds : Float64, failures : Array(String)) : String
      String.build do |io|
        io << "SQLite's own tests on Grant's engine: " << files.size << " files, " << seconds.round(1) << " s\n"
        io << "C SQLite " << SQLiteSQLOracle.version << '\n'
        @report.counts.keys.sort!.each { |name| io << name << ": " << @report.counts[name] << '\n' }
        io << "differences by issue:\n"
        @report.list_of_differences.map { |difference| @known.issue_of(difference) }.tally.to_a.sort_by! { |issue, _| issue || 0_u32 }.each do |issue, amount|
          io << "  " << (issue ? "##{issue}" : "new") << ": " << amount << '\n'
        end
        io << "refused as unsupported, by construct:\n"
        @report.list_of_refusals.map(&.construct).tally.to_a.sort_by! { |construct, amount| {0 - amount, construct} }.each do |construct, amount|
          io << "  " << amount << "  " << construct << '\n'
        end
        absent = @known.list_of_absent_keys(@report, files)
        io << "listed differences this run did not find: " << absent.size << '\n'
        absent.group_by(&.first).each { |issue, list| io << "  #" << issue << ": " << list.size << '\n' }
        failures.each { |failure| io << "FAIL " << failure << '\n' }
        io << (failures.empty? ? "PASS\n" : "FAIL: #{failures.size} findings with no issue\n")
      end
    end
  end
end

case ARGV[0]?
when "run"
  abort "usage: run SUITE.jsonl KNOWN.yml WORKERS REPORT_DIR [FILE.test...]" if ARGV.size < 5
  abort SQLiteEngineReferenceLibrary.pending_reason("the comparison") unless SQLiteEngineReferenceLibrary.linked?
  known = SQLitePublicTests::KnownDifferences.from_yaml(File.read(ARGV[2]))
  run = SQLitePublicTests::SuiteRun.new(File.realpath(ARGV[1]), known, ARGV[3].to_u32, File.expand_path(ARGV[4]), ARGV[5..])
  exit(run.perform ? 0 : 1)
when "file"
  suite, file, work, output = ARGV[1..4]
  records = [] of SQLitePublicTests::Record
  File.each_line(suite) do |line|
    record = SQLitePublicTests::Record.from_json(line)
    records << record if record.file == file
  end
  report = SQLitePublicTests::Report.new
  FileUtils.rm_rf(work)
  Dir.mkdir_p(work)
  # A name no rewriting catches creates its file here, not in the checkout.
  File.open("#{output}.position", "w") do |position|
    Dir.cd(work) { SQLitePublicTests::FileRun.new(work, report, ARGV[5..], position).run(records) }
  end
  File.write(output, report.to_json)
else
  abort "usage: sqlite_engine_public_tests run SUITE.jsonl KNOWN.yml WORKERS REPORT_DIR [FILE.test...]"
end
