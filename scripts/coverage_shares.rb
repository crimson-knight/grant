# frozen_string_literal: true

# Timings are hints for assigning work, never a source of files to run.
# The keys are the exact, ordered lines printed by spec-groups.sh --list-files.
class CoverageShares
  PROFILE = File.join(__dir__, "coverage-seconds.tsv")
  MAX_SECONDS = 45 * 60 # The coverage measurement job's timeout.
  class Invalid < StandardError; end

  # Check bytes before a regexp, split or count can raise ArgumentError.
  # ARGV may be binary in a C locale. Keep the caller's string unchanged.
  def self.utf8(value)
    return unless value.is_a?(String)
    value = value.dup.force_encoding(Encoding::UTF_8) unless value.encoding == Encoding::UTF_8
    value if value.valid_encoding?
  end

  # Boundaries are also checked by coverage-groups.sh before enumerating files.
  def self.position(value)
    match = /\A([1-9][0-9]{0,2})\/([1-9][0-9]{0,2})\z/.match(utf8(value))
    unless match && match[1].to_i <= match[2].to_i
      raise Invalid, "expected K/N with 1 <= K <= N <= 999"
    end

    [match[1].to_i - 1, match[2].to_i]
  end

  # A new group gets the median for its size, or the overall median when the
  # profile has no group of that size. Round a half second up.
  def initialize(lines)
    raise Invalid, "invalid timing row 1" unless lines.is_a?(Array)
    @seconds = {}
    by_size = Hash.new { |h, key| h[key] = [] }
    lines.each_with_index do |raw, i|
      line = CoverageShares.utf8(raw)
      raise Invalid, "invalid timing row #{i + 1}" unless line
      value, group = line.chomp.split("\t", 2)
      unless value&.match?(/\A[1-9][0-9]{0,3}\z/) && value.to_i <= MAX_SECONDS &&
             group && group.match?(%r{\Aspec/[a-zA-Z0-9_./-]+_spec\.cr(?: spec/[a-zA-Z0-9_./-]+_spec\.cr)*\z}) &&
             !group.include?("..") && !@seconds.key?(group)
        raise Invalid, "invalid timing row #{i + 1}"
      end
      @seconds[group] = value.to_i
      by_size[group.count(" ") + 1] << value.to_i
    end
    raise Invalid, "invalid timing row 1" if @seconds.empty?

    @typical = by_size.transform_values { |values| median(values) }
    @overall = median(@seconds.values)
  end

  def seconds(raw)
    weighted_group(raw).last
  end

  # Rebuild the loads from zero for each listing. Never split a program or
  # change the order of the files inside one compiled program.
  def distribute(groups, count)
    raise Invalid, "expected 1 to 999 shares" unless count.is_a?(Integer) && (1..999).cover?(count)
    raise Invalid, "invalid coverage group" unless groups.is_a?(Array)
    costs = {}
    groups.each do |raw|
      group, cost = weighted_group(raw)
      raise Invalid, "duplicate coverage group" if costs.key?(group)
      costs[group] = cost
    end

    shares = Array.new(count) { [] }
    loads = Array.new(count, 0)
    costs.sort_by { |group, cost| [-cost, group] }.each do |group, cost|
      slot = loads.index(loads.min)
      shares[slot] << group
      loads[slot] += cost
    end
    shares
  end

  private

  def weighted_group(raw)
    group = CoverageShares.utf8(raw)
    unless group && group.match?(/[^[:space:]]/) && !group.match?(/[\0\r\n]/)
      raise Invalid, "invalid coverage group"
    end
    [group, @seconds.fetch(group) { @typical.fetch(group.count(" ") + 1, @overall) }]
  end

  def median(values)
    ordered = values.sort
    (ordered[(ordered.size - 1) / 2] + ordered[ordered.size / 2] + 1) / 2
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    slot, count = CoverageShares.position(ARGV.size == 1 ? ARGV.first : nil)
    planner = CoverageShares.new(File.readlines(CoverageShares::PROFILE, chomp: true))
    puts planner.distribute($stdin.readlines(chomp: true), count).fetch(slot)
  rescue CoverageShares::Invalid => error
    warn "coverage-groups: #{error.message}"
    exit 64
  rescue SystemCallError
    warn "coverage-groups: cannot read coverage timings or groups"
    exit 64
  end
end
