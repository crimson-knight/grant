require "../../../spec_helper"

# Walks the decisions of `DensityPace` and `ListPace` in memory: no table, no
# file. A read is one row of the table or one entry of an index.
module ListPaceWalk
  alias Pace = Grant::SQLiteEngine::Query::DensityPace

  # A pace that hands the scan one row at a time: the walk must notice it.
  class ShortStretchPace < Pace
    def dense : UInt32
      super
      1_u32
    end
  end

  # What a search has read when it has come to one place of the table.
  record State, pace : Pace, table_rows : UInt64 = 0, reads : UInt64 = 0, scan_until : UInt64 = 0, mark : UInt64 = 0 do
    # The state after *matches* matches, each *gap* rows after the one before.
    # `MergedListSource` reads the same: an entry for each match, up to
    # `DENSE_ROWS` rows for a measure, every row of a stretch that the scan has,
    # and the first entry of each key after one.
    def after(gap : UInt32, matches : UInt32) : State
      pace = @pace.dup
      row, reads, scan_until, mark = table_rows, @reads, @scan_until, @mark
      matches.times do
        row += gap
        next if row <= scan_until
        reads += 1
        case pace.next_match
        in .go?   then next
        in .mark? then mark = row
        in .measure?
          reads += Math.min(row - mark, Pace::DENSE_ROWS)
          if row - mark <= Pace::DENSE_ROWS
            stretch = pace.dense
            scan_until = row + stretch - 1
            reads += stretch + Grant::SQLiteEngine::Query::ListPace::FEW_KEYS
          else
            pace.sparse
          end
        end
      end
      State.new(pace, row, reads, scan_until, mark)
    end

    # The rows that the scan alone reads up to here, those of a stretch that has
    # begun included.
    def rows_of_a_scan : UInt64
      Math.max(table_rows, scan_until)
    end

    def reads_too_much? : Bool
      reads > rows_of_a_scan + rows_of_a_scan // 4 + 160
    end
  end

  # The rows from match to match: on both sides of the limit of one row in four.
  GAPS = [1_u32, 3_u32, 4_u32, 5_u32, 40_u32]
  # Around the 16 matches of a measure, and past the first one.
  MATCHES = [15_u32, 16_u32, 48_u32, 64_u32, 300_u32]

  # Visits each table of *depth* more stretches; returns the number of states and
  # of those that read too much.
  def self.walk(state : State, depth : UInt8) : {UInt32, UInt32}
    states = 1_u32
    faults = state.reads_too_much? ? 1_u32 : 0_u32
    return {states, faults} if depth == 0
    GAPS.each do |gap|
      MATCHES.each do |matches|
        found = walk(state.after(gap, matches), depth - 1)
        states += found[0]
        faults += found[1]
      end
    end
    {states, faults}
  end
end

describe Grant::SQLiteEngine::Query::DensityPace do
  it "reads at most a quarter more than the scan, for every table of up to three stretches" do
    ListPaceWalk.walk(ListPaceWalk::State.new(Grant::SQLiteEngine::Query::DensityPace.new), 3_u8).should eq({16_276, 0})
  end

  it "is seen to read too much when the scan gets one row at a time" do
    ListPaceWalk.walk(ListPaceWalk::State.new(ListPaceWalk::ShortStretchPace.new), 3_u8)[1].should be > 0
  end

  it "reads few rows where matches are close and few entries where they are far apart" do
    first = ListPaceWalk::State.new(Grant::SQLiteEngine::Query::DensityPace.new)
    # 100,000 rows, each a match: the scan reads nearly all of them.
    dense = first.after(1, 100_000)
    (dense.reads - dense.rows_of_a_scan).should be <= 2_000
    # 4,000,000 rows, one in forty a match.
    first.after(40, 100_000).reads.should be <= 103_000
  end
end

describe Grant::SQLiteEngine::Query::ListPace do
  it "never takes more than one step for four rows, for every number of keys" do
    pace = Grant::SQLiteEngine::Query::ListPace
    turns = 0_u32
    (1_u32..4_096_u32).each do |keys|
      rows = pace.rows_before_first_turn(keys).to_u64
      steps = 0_u64
      20.times do
        turns += 1
        steps += pace.steps_allowed(rows, steps)
        fail "#{steps} steps for #{rows} rows, #{keys} keys" if steps * 4 > rows
        # One entry of each key and the look past the last fit in the first turn.
        fail "#{steps} steps for #{keys} keys" if steps <= keys
        rows += pace.rows_before_next_turn(rows)
      end
    end
    turns.should eq(81_920)
  end

  it "keeps the turns between 16 and 256 rows" do
    pace = Grant::SQLiteEngine::Query::ListPace
    {31_u64, 32_u64, 34_u64, 510_u64, 512_u64, 514_u64}.map { |rows| pace.rows_before_next_turn(rows) }
      .should eq({16, 16, 17, 255, 256, 256})
  end
end
