require "../../../spec_helper"

# Walks the decisions of `DensityPace` and `ReadBalance` in memory: no table, no
# file. A read is one row of the table or one entry of an index.
module ListPaceWalk
  alias Pace = Grant::SQLiteEngine::Query::DensityPace

  # A pace that hands the scan one row at a time: the walk must notice it.
  class ShortStretchPace < Pace
    private def dense : UInt32
      super
      1_u32
    end
  end

  # What a search has read when it has come to one place of the table.
  record State, pace : Pace, table_rows : UInt64 = 0, reads : UInt64 = 0, scan_until : UInt64 = 0 do
    # The state after *matches* matches, each *gap* rows after the one before. The
    # pace decides by the very step that `MergedListSource` takes for a match. That
    # source reads the same: an entry for each match, up to `DENSE_ROWS` rows for a
    # measure, every row of a stretch that the scan has, and after one the first
    # entries of each key, which it has read before it too.
    def after(gap : UInt32, matches : UInt32) : State
      pace = @pace.dup
      row, reads, scan_until = table_rows, @reads, @scan_until
      matches.times do
        row += gap
        next if row <= scan_until
        reads += 1
        stretch = pace.rows_for_the_scan(row.to_i64) do |mark|
          distance = row - mark
          reads += Math.min(distance, Pace::DENSE_ROWS)
          Math.min(distance, Pace::DENSE_ROWS + 1).to_u32
        end
        next if stretch == 0
        scan_until = row + stretch - 1
        reads += stretch + 2 * Grant::SQLiteEngine::Query::ListPace::FEW_KEYS
      end
      State.new(pace, row, reads, scan_until)
    end

    # The rows that the scan alone reads up to here, those of a stretch that has
    # begun included.
    def rows_of_a_scan : UInt64
      Math.max(table_rows, scan_until)
    end

    def reads_too_much? : Bool
      reads > rows_of_a_scan + rows_of_a_scan // 4 + 48
    end
  end

  # The rows that the scan gets for each of *matches* matches, each *gap* rows after
  # the one before; 0 where the search goes on.
  def self.stretches(pace : Pace, gap : UInt32, matches : UInt32) : Array(UInt32)
    Array.new(matches) { |index| pace.rows_for_the_scan(index.to_i64 * gap) { |mark| (index.to_i64 * gap - mark).to_u32 } }
  end

  # The matches at which *pace* measures, counted from 1, among *matches* that lie
  # *gap* rows apart, each with the place of its mark.
  def self.measures(pace : Pace, gap : UInt32, matches : UInt32) : Array({UInt32, Int64})
    found = [] of {UInt32, Int64}
    (1_u32..matches).each do |match|
      pace.rows_for_the_scan(match.to_i64) do |mark|
        found << {match, mark}
        gap * Pace::MEASURED_MATCHES
      end
    end
    found
  end

  # The rows from match to match: on both sides of the limit of one row in four.
  GAPS = [1_u32, 3_u32, 4_u32, 5_u32, 40_u32]
  # Around the 16 matches of a measure, and up to and past the first one.
  MATCHES = [15_u32, 16_u32, 240_u32, 256_u32, 1_200_u32]

  # Each search with nothing owed, whatever the ones before it cost: the walk
  # must notice it.
  class CarelessBalance < Grant::SQLiteEngine::Query::ReadBalance
    def goes_first? : Bool
      true
    end
  end

  # One run of a subquery or a joined table: the rows of its table, the row at
  # which the plain plan stops (nil: it reads all), and whether each run reads
  # the whole table.
  record Run, rows : UInt32, stops_at : UInt32?, is_whole : Bool

  # Tables of a few rows and of many, runs that stop at once, after a while and
  # never, runs over a short range of a table.
  RUNS = [Run.new(5, nil, true), Run.new(5, 1, true), Run.new(50_000, nil, true), Run.new(50_000, 1, true), Run.new(50_000, 40, true),
          Run.new(50_000, 200, true), Run.new(2, nil, false), Run.new(400, 390, false)]

  # What `MergedListSource` reads for *run* with one match at most, for *keys* keys.
  def self.reads_of(run : Run, keys : UInt32, balance : Grant::SQLiteEngine::Query::ReadBalance) : UInt32
    balance.next_run
    reads = 0_u32
    unless balance.goes_first?
      wait = balance.rows_before(keys)
      plain = run.stops_at || run.rows
      return plain if plain <= wait
      reads += wait
      balance.plain_reads(wait)
    end
    keys.times { balance.search_reads }
    if run.stops_at
      balance.row_given
    elsif run.is_whole
      balance.whole_table_read
    end
    reads + keys
  end

  # Follows each order of *depth* runs; returns the number of orders and of those
  # that read more than a quarter over the plain plan and one search.
  def self.walk_runs(keys : UInt32, depth : UInt8, balance_type : Grant::SQLiteEngine::Query::ReadBalance.class) : {UInt32, UInt32}
    orders = faults = 0_u32
    RUNS.repeated_permutations(depth.to_i).each do |list_of_runs|
      balance = balance_type.new
      reads = list_of_runs.sum { |run| reads_of(run, keys, balance) }
      plain = list_of_runs.sum { |run| run.stops_at || run.rows }
      orders += 1
      faults += 1 if reads > plain + plain // 4 + keys + 1
    end
    {orders, faults}
  end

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
    ListPaceWalk.walk(ListPaceWalk::State.new(Grant::SQLiteEngine::Query::DensityPace.new, reads: 16_u64), 3_u8).should eq({16_276, 0})
  end

  it "is seen to read too much when the scan gets one row at a time" do
    dense = ListPaceWalk::State.new(ListPaceWalk::ShortStretchPace.new).after(1, 100_000)
    (dense.reads - dense.rows_of_a_scan).should be > 2_000
  end

  it "reads few rows where matches are close and few entries where they are far apart" do
    first = ListPaceWalk::State.new(Grant::SQLiteEngine::Query::DensityPace.new)
    # 100,000 rows, each a match: the scan reads nearly all of them.
    dense = first.after(1, 100_000)
    (dense.reads - dense.rows_of_a_scan).should be <= 2_000
    # 4,000,000 rows, one in forty a match.
    first.after(40, 100_000).reads.should be <= 103_000
  end

  it "finds one match in two hundred by itself at most where each of 200,000 rows is a match" do
    pace = Grant::SQLiteEngine::Query::DensityPace.new
    rows = matches = 0_u32
    while rows < 200_000
      rows += 1
      matches += 1
      stretch = pace.rows_for_the_scan(rows.to_i64) { |mark| (rows - mark).to_u32 }
      rows += stretch - 1 if stretch > 0
    end
    matches.should be <= 1_000
  end

  describe "#rows_for_the_scan" do
    it "measures the first time after 256 matches, from the place of the one 16 before" do
      ListPaceWalk.measures(ListPaceWalk::Pace.new, 1, 256).should eq([{256, 240}])
    end

    it "takes the mark again for each measure" do
      # Dense: 32 matches after each stretch. Far apart: 512, then 1,024.
      ListPaceWalk.measures(ListPaceWalk::Pace.new, 1, 320).should eq([{256, 240}, {288, 272}, {320, 304}])
      ListPaceWalk.measures(ListPaceWalk::Pace.new, 5, 1_792).should eq([{256, 240}, {768, 752}, {1_792, 1_776}])
    end

    it "gives a stretch of 256 rows again after one place where the matches lie far apart" do
      pace = ListPaceWalk::Pace.new
      # The state before: the third stretch in a row would be 1,024 rows.
      ListPaceWalk.stretches(pace, 1, 288).reject(0).should eq([256, 512])
      # The measure that finds them far apart, then the first one after it.
      ListPaceWalk.stretches(pace, 5, 32).reject(0).should be_empty
      list_of_stretches = ListPaceWalk.stretches(pace, 1, 512)
      list_of_stretches.index { |rows| rows > 0 }.should eq(511)
      list_of_stretches[511].should eq(256)
    end

    context "at the boundary: 64 rows from the mark, and the longest interval and stretch" do
      it "leaves the stretch to the scan" do
        ListPaceWalk.stretches(ListPaceWalk::Pace.new, 4, 256)[255].should eq(256)
      end

      it "doubles the stretch up to 16,384 rows" do
        # The first after 256 matches, then six more, each after 32.
        ListPaceWalk.stretches(ListPaceWalk::Pace.new, 1, 256_u32 + 6 * 32).reject(0).should eq([256, 512, 1_024, 2_048, 4_096, 8_192, 16_384])
      end

      it "doubles the matches between two measures up to 4,096" do
        measured = ListPaceWalk.measures(ListPaceWalk::Pace.new, 5, 256_u32 + 512 + 1_024 + 2_048 + 4_096).map(&.first)
        measured.should eq([256, 768, 1_792, 3_840, 7_936])
      end
    end

    context "just past the boundary: 65 rows from the mark, and one step more" do
      it "goes on with the search" do
        pace = ListPaceWalk::Pace.new
        255.times { |index| pace.rows_for_the_scan(index.to_i64) { 0_u32 } }
        rows = pace.rows_for_the_scan(255) { 65_u32 }
        rows.should_not eq(256)
        rows.should eq(0)
      end

      it "gives 16,384 rows again, not 32,768" do
        list_of_stretches = ListPaceWalk.stretches(ListPaceWalk::Pace.new, 1, 256_u32 + 7 * 32).reject(0)
        list_of_stretches.last.should_not eq(32_768)
        list_of_stretches.last(2).should eq([16_384, 16_384])
      end

      it "measures after 4,096 matches again, not 8,192" do
        measured = ListPaceWalk.measures(ListPaceWalk::Pace.new, 5, 7_936_u32 + 8_192).map(&.first)
        measured[5]?.should_not eq(7_936 + 8_192)
        measured[5..].should eq([7_936 + 4_096, 7_936 + 8_192])
      end
    end
  end

  describe "#restart" do
    it "gives the next outer row the same steps as a new pace" do
      pace = ListPaceWalk::Pace.new
      before = ListPaceWalk.stretches(pace, 1, 600)
      pace.restart
      ListPaceWalk.stretches(pace, 1, 600).should eq(before)
    end

    context "at the boundary: one match before the first measure" do
      it "measures 256 matches later" do
        pace = ListPaceWalk::Pace.new
        ListPaceWalk.measures(pace, 1, 255).should be_empty
        pace.restart
        ListPaceWalk.measures(pace, 1, 256).should eq([{256, 240}])
      end
    end

    context "just past the boundary: after the second stretch" do
      it "measures after 256 matches again, not 32, and gives a stretch of 256 rows" do
        pace = ListPaceWalk::Pace.new
        ListPaceWalk.stretches(pace, 1, 300).reject(0).should eq([256, 512])
        pace.restart
        list_of_stretches = ListPaceWalk.stretches(pace, 1, 256)
        list_of_stretches.index { |rows| rows > 0 }.should_not eq(31)
        list_of_stretches.index { |rows| rows > 0 }.should eq(255)
        list_of_stretches[255].should eq(256)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ReadBalance do
  it "keeps a quarter over the plain plan and one search, for each order of five runs" do
    [1_u32, 3_u32, 16_u32].each do |keys|
      ListPaceWalk.walk_runs(keys, 5_u8, Grant::SQLiteEngine::Query::ReadBalance).should eq({32_768, 0})
    end
  end

  it "is seen to read too much when each run searches first" do
    ListPaceWalk.walk_runs(16, 5_u8, ListPaceWalk::CarelessBalance)[1].should be > 0
  end

  it "searches first again once a whole table has paid for it" do
    balance = Grant::SQLiteEngine::Query::ReadBalance.new
    rare = ListPaceWalk::Run.new(50_000, nil, true)
    list_of_reads = Array.new(5) { ListPaceWalk.reads_of(rare, 3, balance) }
    list_of_reads.should eq([3, 27, 3, 3, 3])
  end

  it "never takes more than one step for four rows, for every number of keys" do
    turns = 0_u32
    (1_u32..4_096_u32).each do |keys|
      balance = Grant::SQLiteEngine::Query::ReadBalance.new
      wait = balance.rows_before(keys + 1)
      rows = 0_u64
      steps = 0_u64
      20.times do
        turns += 1
        balance.plain_reads(wait)
        rows += wait
        while balance.allows_a_read?
          balance.search_reads
          steps += 1
        end
        fail "#{steps} steps for #{rows} rows, #{keys} keys" if steps * 4 > rows
        # One entry of each key and the look past the last fit in the first turn.
        fail "#{steps} steps for #{keys} keys" if steps <= keys
        wait = Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(rows)
      end
    end
    turns.should eq(81_920)
  end

  describe "#rows_before" do
    it "asks four rows for each read of the search, and what is owed" do
      balance = Grant::SQLiteEngine::Query::ReadBalance.new
      3.times { balance.search_reads }
      balance.rows_before(17).should eq(80)
    end

    context "at the boundary: nothing owed" do
      it "asks for the reads alone" do
        Grant::SQLiteEngine::Query::ReadBalance.new.rows_before(17).should eq(68)
      end
    end

    context "just past the boundary: rows paid in advance, and more rows than a pause can count" do
      it "still asks for the reads, and stays below the number that means no pause" do
        balance = Grant::SQLiteEngine::Query::ReadBalance.new
        balance.plain_reads(1)
        balance.rows_before(17).should eq(68)
        balance.rows_before(UInt32::MAX).should_not eq(UInt32::MAX)
        balance.rows_before(UInt32::MAX).should eq(UInt32::MAX - 1)
      end
    end
  end

  describe "#search_reads" do
    it "costs four rows for each read" do
      balance = Grant::SQLiteEngine::Query::ReadBalance.new
      3.times { balance.search_reads }
      balance.owed.should eq(12)
    end

    context "at the boundary: the reads that rows have paid for" do
      it "lets the next search go first" do
        balance = Grant::SQLiteEngine::Query::ReadBalance.new
        balance.plain_reads(12)
        3.times { balance.search_reads }
        balance.goes_first?.should be_true
      end
    end

    context "just past the boundary: one row fewer has paid" do
      it "makes the next search wait" do
        balance = Grant::SQLiteEngine::Query::ReadBalance.new
        balance.plain_reads(11)
        3.times { balance.search_reads }
        balance.goes_first?.should_not be_true
      end
    end
  end

  describe "#plain_reads" do
    it "pays one for each row" do
      balance = Grant::SQLiteEngine::Query::ReadBalance.new
      balance.plain_reads(100)
      balance.owed.should eq(-100)
    end

    context "at the boundary: four rows" do
      it "pays for one read of the search" do
        balance = Grant::SQLiteEngine::Query::ReadBalance.new
        balance.plain_reads(4)
        balance.allows_a_read?.should be_true
      end
    end

    context "just past the boundary: three rows" do
      it "pays for no read" do
        balance = Grant::SQLiteEngine::Query::ReadBalance.new
        balance.plain_reads(3)
        balance.allows_a_read?.should_not be_true
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ListPace do
  describe ".rows_before_next_turn" do
    it "waits half as many rows as were read" do
      Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(100).should eq(50)
    end

    context "at the boundary: 32 and 512 rows read" do
      it "waits 16 and 256" do
        Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(32).should eq(16)
        Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(512).should eq(256)
      end
    end

    context "just past the boundary: 30 and 514 rows read" do
      it "waits 16 and 256 too, not half" do
        Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(30).should_not eq(15)
        Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(30).should eq(16)
        Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(514).should_not eq(257)
        Grant::SQLiteEngine::Query::ListPace.rows_before_next_turn(514).should eq(256)
      end
    end
  end
end
