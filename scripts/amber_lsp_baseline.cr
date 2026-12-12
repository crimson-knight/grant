require "json"

# The amber-lsp baseline: how many blocking findings `amber-lsp check --all`
# may report per file and rule. CI fails on any finding beyond it, on any
# entry above today's count (so a fix must lower the baseline), and on a
# baseline whose total for a rule rises above the base branch's. Run by
# `scripts/check_amber_lsp_baseline.cr`; see CONTRIBUTING.md, "Lint".
module GrantLintBaseline
  # File path => rule id => number of blocking findings.
  alias CountsByRule = Hash(String, UInt32)
  alias CountsByPath = Hash(String, CountsByRule)

  BLOCKING = "blocking"

  # Raised for a report or baseline the checker cannot read.
  class InvalidInput < Exception
  end

  # One finding from `amber-lsp check --format json`; other fields are ignored.
  struct Finding
    include JSON::Serializable

    getter path : String
    getter rule : String
    getter classification : String

    def initialize(@path : String, @rule : String, @classification : String)
    end

    # Returns whether the finding fails `amber-lsp check`.
    def blocking? : Bool
      classification == BLOCKING
    end
  end

  # The JSON document `amber-lsp check --format json` prints.
  struct Report
    include JSON::Serializable

    @[JSON::Field(key: "issues")]
    getter list_of_findings : Array(Finding)

    def initialize(@list_of_findings : Array(Finding))
    end

    # Parses *json*, raising `InvalidInput` when it is not an amber-lsp report.
    def self.parse(json : String) : Report
      from_json(json)
    rescue ex : JSON::ParseException | JSON::SerializableError
      raise InvalidInput.new("amber-lsp report is not valid: #{ex.message}", cause: ex)
    end
  end

  # The committed baseline file.
  struct Baseline
    include JSON::Serializable

    # The amber_cli commit whose amber-lsp produced the counts.
    getter amber_lsp_commit : String
    getter counts : CountsByPath

    def initialize(@amber_lsp_commit : String, @counts : CountsByPath)
    end

    # Parses *json*, raising `InvalidInput` when it is not a baseline (a count
    # outside 0..UInt32::MAX is not one).
    def self.parse(json : String) : Baseline
      from_json(json)
    rescue ex : JSON::ParseException | JSON::SerializableError
      raise InvalidInput.new("amber-lsp baseline is not valid: #{ex.message}", cause: ex)
    end

    # Returns the summed count for *rule* over every file.
    def total_for(rule : String) : UInt64
      counts.each_value.sum(0_u64) { |counts_by_rule| counts_by_rule.fetch(rule, 0_u32).to_u64 }
    end

    # Returns every rule id the baseline counts, sorted.
    def list_of_rules : Array(String)
      counts.values.flat_map(&.keys).uniq!.sort!
    end

    # Writes the baseline with paths and rules sorted, one count per line, so
    # a burn-down reads as a short diff.
    def to_sorted_json : String
      sorted_counts = CountsByPath.new
      counts.keys.sort!.each do |path|
        counts_by_rule = counts[path]
        sorted_counts[path] = counts_by_rule.keys.sort!.each_with_object(CountsByRule.new) do |rule, sorted_by_rule|
          sorted_by_rule[rule] = counts_by_rule[rule]
        end
      end
      Baseline.new(amber_lsp_commit, sorted_counts).to_pretty_json + "\n"
    end
  end

  # Counts the blocking findings of a report by file and rule.
  class CountBlockingFindings
    def initialize(@report : Report)
    end

    # Returns, for each file with a blocking finding, the number of blocking
    # findings of each rule; advisory findings are left out.
    def perform : CountsByPath
      counts = CountsByPath.new
      @report.list_of_findings.each do |finding|
        next unless finding.blocking?

        counts_by_rule = counts[finding.path] ||= CountsByRule.new
        counts_by_rule[finding.rule] = counts_by_rule.fetch(finding.rule, 0_u32) + 1_u32
      end
      counts
    end
  end

  # Compares today's counts with the baseline and with the base branch's
  # baseline. Returns one line per problem; an empty list passes.
  #
  # Pass the baseline itself as *base_baseline* when there is no base branch
  # (a push or a scheduled run). When the two baselines name different
  # amber-lsp commits, the totals check is skipped: a newer amber-lsp may find
  # more, and the pin bump regenerates the baseline.
  class CompareWithBaseline
    def initialize(
      @current_counts : CountsByPath,
      @baseline : Baseline,
      @base_baseline : Baseline,
      @amber_lsp_commit : String,
    )
    end

    # Returns one line per problem, sorted by file and rule, then the totals
    # problems by rule; an empty list means the check passes.
    def perform : Array(String)
      list_of_problems = [] of String
      if @baseline.amber_lsp_commit != @amber_lsp_commit
        list_of_problems << "The baseline was made by amber-lsp #{@baseline.amber_lsp_commit}, but CI built #{@amber_lsp_commit}; regenerate it with scripts/check_amber_lsp_baseline.cr write"
        return list_of_problems
      end

      list_of_paths = (@current_counts.keys + @baseline.counts.keys).uniq!.sort!
      list_of_paths.each { |path| compare_path(path, list_of_problems) }
      compare_totals_with_base(list_of_problems)
      list_of_problems
    end

    private def compare_path(path : String, list_of_problems : Array(String)) : Nil
      current_by_rule = @current_counts.fetch(path) { CountsByRule.new }
      allowed_by_rule = @baseline.counts.fetch(path) { CountsByRule.new }
      (current_by_rule.keys + allowed_by_rule.keys).uniq!.sort!.each do |rule|
        current = current_by_rule.fetch(rule, 0_u32)
        allowed = allowed_by_rule.fetch(rule, 0_u32)
        if current > allowed
          list_of_problems << "#{path}: #{rule} has #{current} blocking finding(s), the baseline allows #{allowed}; fix the new one(s)"
        elsif current < allowed
          list_of_problems << "#{path}: #{rule} has #{current} blocking finding(s), the baseline still lists #{allowed}; lower the baseline (scripts/check_amber_lsp_baseline.cr write)"
        end
      end
    end

    private def compare_totals_with_base(list_of_problems : Array(String)) : Nil
      return unless @base_baseline.amber_lsp_commit == @baseline.amber_lsp_commit

      (@baseline.list_of_rules + @base_baseline.list_of_rules).uniq!.sort!.each do |rule|
        total = @baseline.total_for(rule)
        base_total = @base_baseline.total_for(rule)
        if total > base_total
          list_of_problems << "#{rule}: the baseline allows #{total} finding(s) in total, the base branch allows #{base_total}; the baseline only shrinks"
        end
      end
    end
  end
end
