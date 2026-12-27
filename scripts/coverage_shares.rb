# frozen_string_literal: true

# Timings are hints for assigning work, never a source of files to run.
# The keys are the exact, ordered lines printed by spec-groups.sh --list-files.
class CoverageShares
  PROFILE = File.join(__dir__, "coverage-seconds.tsv")
  MAX_SECONDS = 45 * 60 # The coverage measurement job's timeout.
  class Invalid < StandardError; end

  # Boundaries are also checked by coverage-groups.sh before enumerating files.
  def self.position(value)
    match = /\A([1-9][0-9]{0,2})\/([1-9][0-9]{0,2})\z/.match(value)
    unless match && match[1].to_i <= match[2].to_i
      raise Invalid, "expected K/N with 1 <= K <= N <= 999"
    end

    [match[1].to_i - 1, match[2].to_i]
  end

  # A new group gets the median for its size, or the overall median when the
  # profile has no group of that size. Round a half second up.
  def initialize(lines)
    @seconds = {}
    by_size = Hash.new { |h, key| h[key] = [] }
    lines.each_with_index do |line, i|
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

  def seconds(group)
    @seconds.fetch(group) { @typical.fetch(group.count(" ") + 1, @overall) }
  end

  # Rebuild the loads from zero for each listing. Never split a program or
  # change the order of the files inside one compiled program.
  def distribute(groups, count)
    raise Invalid, "expected 1 to 999 shares" unless count.is_a?(Integer) && (1..999).cover?(count)
    raise Invalid, "duplicate coverage group" unless groups.uniq.size == groups.size

    shares = Array.new(count) { [] }
    loads = Array.new(count, 0)
    groups.sort_by { |group| [-seconds(group), group] }.each do |group|
      slot = loads.index(loads.min)
      shares[slot] << group
      loads[slot] += seconds(group)
    end
    shares
  end

  private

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
