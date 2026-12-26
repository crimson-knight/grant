# The faults of the standing sets that are known and not fixed yet, so that a red
# set means a new one. `known_faults.txt` has one line for each: its issue, the
# set, the seed, a part of the gate's text and the whole statement that has the
# fault. A seed has a line for each of its faults. A fix takes its lines out in the same pull request:
# a listed fault the set no longer has is printed as "fixed" and fails the run.
module KnownFaults
  record Known, issue : String, kind : String, seed : UInt64, text : String, statement : String

  # What stands before the statement in a fault's text.
  AT = "\n  at: "

  LIST = parse({{ read_file("#{__DIR__}/known_faults.txt") }})

  # Reads lines such as `#497 rebuild 4760073: pinned [] error => DROP TABLE t`.
  def self.parse(lines : String) : Array(Known)
    list_of_known = [] of Known
    lines.each_line.with_index(1) do |line, number|
      next if line.empty? || line.starts_with?("# ")
      match = line.match(/\A(#\d+) (\w+) (\d+): (.+) => (.+)\z/)
      raise ArgumentError.new("line #{number} is not ISSUE SET SEED: TEXT => STATEMENT") unless match
      list_of_known << Known.new(match[1], match[2], match[3].to_u64, match[4], match[5])
    end
    list_of_known
  end

  # The faults of *list* that a run of *seeds* no longer has.
  def self.fixed(list : Array(Known), kind : String, seeds : Range(UInt64, UInt64), list_of_faults : Array(String)) : Array(Known)
    list.select { |known| known.kind == kind && seeds.includes?(known.seed) && list_of_faults.none? { |fault| issue_of([known], kind, fault) } }
  end

  # The issue of *fault*, a text of the gate that starts with its seed and ends
  # with its statement, or nil.
  def self.issue_of(list : Array(Known), kind : String, fault : String) : String?
    list.find { |known| known.kind == kind && fault.starts_with?(/seed #{known.seed}\b/) && fault.includes?(known.text) && fault.ends_with?("#{AT}#{known.statement}") }.try(&.issue)
  end
end
