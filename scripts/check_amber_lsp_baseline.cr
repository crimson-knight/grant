# Compares an `amber-lsp check --all --format json` report with the committed
# baseline, or rewrites the baseline from a report.
#
#   crystal run scripts/check_amber_lsp_baseline.cr -- check REPORT BASELINE BASE_BASELINE AMBER_LSP_COMMIT
#   crystal run scripts/check_amber_lsp_baseline.cr -- write REPORT BASELINE AMBER_LSP_COMMIT
#
# `check` exits 1 when a problem is found and prints one line per problem.
# Both commands exit 2 on a usage error or an unreadable file.
require "./amber_lsp_baseline"

USAGE = <<-TEXT
  Usage: check_amber_lsp_baseline check REPORT BASELINE BASE_BASELINE AMBER_LSP_COMMIT
         check_amber_lsp_baseline write REPORT BASELINE AMBER_LSP_COMMIT
  TEXT

# Reads and parses the amber-lsp report at *path*.
private def read_report(path : String) : GrantLintBaseline::Report
  GrantLintBaseline::Report.parse(File.read(path))
end

# Reads and parses the baseline at *path*.
private def read_baseline(path : String) : GrantLintBaseline::Baseline
  GrantLintBaseline::Baseline.parse(File.read(path))
end

# Prints each problem and returns 1, or prints a pass line and returns 0.
private def run_check(report_path : String, baseline_path : String, base_baseline_path : String, amber_lsp_commit : String) : Int32
  current_counts = GrantLintBaseline::CountBlockingFindings.new(read_report(report_path)).perform
  list_of_problems = GrantLintBaseline::CompareWithBaseline.new(
    current_counts,
    read_baseline(baseline_path),
    read_baseline(base_baseline_path),
    amber_lsp_commit,
  ).perform
  if list_of_problems.empty?
    STDOUT.puts "amber-lsp baseline: no finding beyond #{baseline_path}"
    return 0
  end

  list_of_problems.each { |problem| STDOUT.puts problem }
  STDOUT.puts "amber-lsp baseline: #{list_of_problems.size} problem(s)"
  1
end

# Rewrites the baseline from the report's blocking findings and returns 0.
private def run_write(report_path : String, baseline_path : String, amber_lsp_commit : String) : Int32
  current_counts = GrantLintBaseline::CountBlockingFindings.new(read_report(report_path)).perform
  File.write(baseline_path, GrantLintBaseline::Baseline.new(amber_lsp_commit, current_counts).to_sorted_json)
  STDOUT.puts "amber-lsp baseline: wrote #{baseline_path}"
  0
end

exit_status = begin
  command = ARGV[0]?
  if command == "check" && ARGV.size == 5
    run_check(ARGV[1], ARGV[2], ARGV[3], ARGV[4])
  elsif command == "write" && ARGV.size == 4
    run_write(ARGV[1], ARGV[2], ARGV[3])
  else
    STDERR.puts USAGE
    2
  end
rescue ex : GrantLintBaseline::InvalidInput | File::Error
  STDERR.puts "amber-lsp baseline: #{ex.message}"
  2
end
exit exit_status
