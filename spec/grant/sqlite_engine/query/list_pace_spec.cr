require "../../../spec_helper"

# Walks the decisions of `DensityPace` and `ReadBalance` in memory: no table, no
# file. A read is one row of the table or one entry of an index.
module ListPaceWalk
  alias Pace = Grant::SQLiteEngine::Query::DensityPace
  alias Balance = Grant::SQLiteEngine::Query::ReadBalance

  # The promise: a quarter over the reads of the plain plan, and `MOST_READS_AHEAD`.
  def self.too_much?(reads : UInt64, plain : UInt64) : Bool
    reads * 4 > plain * 5 + 4 * Balance::MOST_READS_AHEAD
  end

  # A table with rowids 1 to *rows*, and the rowids that match.
  record Table, rows : UInt32, list_of_matches : Array(UInt32) do
    # *stretches*: pairs of a distance and a number of matches at that distance.
    def self.of(stretches : Enumerable({UInt32, UInt32})) : Table
      row = 0_u32
      list_of_matches = [] of UInt32
      stretches.each { |gap, matches| matches.times { list_of_matches << (row += gap) } }
      new(row, list_of_matches)
    end
  end

  # A joined table or subquery that `MergedListSource` searches, opened once for
  # each outer row. It takes each step with the running classes and reads what the
  # source reads: an entry for each key when the runs find their places, the row of
  # a match unless the entry is enough, the entry behind it, each row of the scan.
  class Search
    getter reads = 0_u64
    # The reads of the plain plan up to the same row of the answer.
    getter plain = 0_u64
    # The rows of the answer that came with more reads than the promise allows.
    getter faults = 0_u32
    getter answers = 0_u64
    getter most_owed = 0_i64

    def initialize(@keys : UInt32, @reads_the_row : Bool, @is_whole : Bool, @balance : Balance = Balance.new, @pace : Pace = Pace.new)
    end

    # Another statement writes between two outer rows.
    def write : Nil
      @balance.table_changed
    end

    # Reads *table* for one outer row, to its end or to match number *limit*.
    def open(table : Table, limit : UInt32 = UInt32::MAX) : Nil
      @balance.next_run
      @pace.restart
      before = plain
      # The last row that is behind, and the next match.
      row = 0_u32
      match = 0
      waits = @balance.goes_first? ? 0_u32 : @balance.rows_before(@keys)
      loop do
        if waits > 0
          stop = row.to_u64 + waits
          while row < table.rows && row < stop
            row += 1
            @reads += 1
            next unless table.list_of_matches[match]? == row
            match += 1
            answer(before + row)
            return if match == limit
          end
          break if row < stop
          @balance.plain_reads(waits)
          @pace.stretch_read(row.to_i64, waits)
          waits = 0_u32
        end
        read(@keys)
        waits = search(table, match, limit, before)
        match = table.list_of_matches.bsearch_index { |rowid| rowid >= @stopped_at } || table.list_of_matches.size
        return if match == limit
        break if waits == 0
        row = @stopped_at - 1
      end
      @balance.whole_table_read if @is_whole && waits == 0
      @plain = before + table.rows
      check
    end

    @stopped_at = 0_u32

    # Gives matches from number *match* on; returns the rows that the scan reads
    # next, from `@stopped_at` on, 0 at the end.
    private def search(table : Table, match : Int32, limit : UInt32, before : UInt64) : UInt32
      while rowid = table.list_of_matches[match]?
        @stopped_at = rowid
        is_paid = @balance.allows_a_match?(@reads_the_row)
        rows = @pace.rows_for_the_scan(rowid.to_i64, is_paid, @balance.rows_before(@keys))
        return rows if rows > 0
        @balance.row_given
        read(1) if @reads_the_row
        match += 1
        answer(before + rowid)
        @stopped_at = rowid + 1
        return 0_u32 if match == limit
        read(1)
      end
      @stopped_at = table.rows + 1
      0_u32
    end

    private def read(count : UInt32) : Nil
      count.times { @balance.search_reads }
      @reads += count
      @most_owed = Math.max(@most_owed, @balance.owed)
    end

    private def answer(@plain : UInt64) : Nil
      @answers += 1
      check
    end

    private def check : Nil
      @faults += 1 if ListPaceWalk.too_much?(reads, plain)
    end
  end

  # Broken versions, which the walk must notice.
  class EndlessCredit < Balance
    def allows_a_match?(reads_the_row : Bool) : Bool
      true
    end
  end

  class UnpaidRows < Balance
    def allows_a_match?(reads_the_row : Bool) : Bool
      super(false)
    end

    def row_given : Nil
      super
      plain_reads(4)
    end
  end

  class CarelessBalance < Balance
    def goes_first? : Bool
      true
    end
  end

  class StaleBalance < Balance
    def table_changed : Nil
    end
  end

  class ForgetfulBalance < Balance
    def next_run : Nil
      restart
    end
  end

  # The rows from match to match, on both sides of one row in four.
  GAPS = [1_u32, 2_u32, 4_u32, 5_u32, 40_u32, 200_u32]
  # The matches at one distance: around those that a search may owe for (63), a
  # look (256), and more than two looks.
  MATCHES = [1_u32, 10_u32, 63_u32, 64_u32, 257_u32, 800_u32]
  # The outer rows, and the match at which each run stops: at none, at a page.
  OUTER_ROWS = [1_u32, 19_u32, 500_u32]
  LIMITS     = [UInt32::MAX, 1_u32, 100_u32]

  # Each table of one or two stretches.
  def self.tables : Array(Table)
    pairs = GAPS.cartesian_product(MATCHES)
    pairs.map { |pair| Table.of([pair]) } + pairs.cartesian_product(pairs).map { |first, second| Table.of([first, second]) }
  end

  # Reads each table with every combination of the axes; returns the number of
  # runs, of rows of the answers and of those that came with too many reads.
  def self.walk(balance_type : Balance.class, tables : Array(Table) = self.tables, list_of_keys = [1_u32, 3_u32, 16_u32]) : {UInt32, UInt64, UInt64}
    runs = 0_u32
    answers = faults = 0_u64
    tables.each do |table|
      list_of_keys.each_cartesian([true, false], [true, false], OUTER_ROWS, LIMITS) do |(keys, reads_the_row, is_whole, outer_rows, limit)|
        # Many outer rows meet the short tables; the long ones repeat a few times.
        outer_rows = Math.min(outer_rows, Math.max(20_000_u32 // table.rows, 2))
        search = Search.new(keys, reads_the_row, is_whole, balance_type.new)
        outer_rows.times { search.open(table, limit) }
        runs += outer_rows
        answers += search.answers
        faults += search.faults
      end
    end
    {runs, answers, faults}
  end

  # A pace that walks along a table with one row for each rowid.
  class WalkedPace < Pace
    # The last rowid that was read.
    property rowid = 0_i64

    def restart : Nil
      super
      @rowid = 0_i64
    end

    # Gives *matches* matches, one in *gap* rows; returns the numbers of those at
    # which the scan goes on, each with the rows of the stretch.
    def stretches(gap : UInt32, matches : UInt32) : Array({UInt32, UInt32})
      found = [] of {UInt32, UInt32}
      (1_u32..matches).each do |match|
        @rowid += gap
        rows = rows_for_the_scan(@rowid, true, 0)
        next if rows == 0
        found << {match, rows}
        @rowid += rows - 1
        stretch_read(@rowid, rows)
      end
      found
    end
  end
end

describe Grant::SQLiteEngine::Query::DensityPace do
  it "finds one match in two hundred by itself at most where each of 200,000 rows is a match" do
    {true, false}.each do |reads_the_row|
      search = ListPaceWalk::Search.new(16, reads_the_row, true)
      search.open(ListPaceWalk::Table.of([{1_u32, 200_000_u32}]))
      # Each match costs a read or two more than the scan of its row.
      (search.reads - 200_000).should be <= 1_500
    end
  end

  it "reads few entries where matches are far apart, in one long table" do
    # 200,000 rows, one in two hundred a match.
    table = ListPaceWalk::Table.of([{200_u32, 1_000_u32}])
    reads = {false, true}.map { |reads_the_row| ListPaceWalk::Search.new(3, reads_the_row, true).tap(&.open(table)).reads }
    reads[0].should be <= 1_300
    reads[1].should be <= 5_500
  end

  # The tables of 100,000 rows and more that a search is for, with the most reads
  # when it reads the row of each match and when the entry is enough. The first
  # look, 256 matches, and a stretch of 64 rows at each look come on top.
  {
    {"one match in 40 rows", [{40_u32, 5_000_u32}], 28_100, 5_350},
    {"one match in 50 rows", [{50_u32, 4_000_u32}], 22_900, 4_350},
    {"one match in 200 rows", [{200_u32, 1_000_u32}], 6_100, 1_200},
    # The stretch that runs when the close matches end is as long as they were.
    {"20,000 matches in a row, then one in 200 rows", [{1_u32, 20_000_u32}, {200_u32, 500_u32}], 36_000, 35_000},
    {"one match in 200 rows, then 20,000 in a row", [{200_u32, 500_u32}, {1_u32, 20_000_u32}], 23_500, 20_900},
    {"16 owners with 300 children in a row each", [{10_000_u32, 1_u32}, {1_u32, 299_u32}] * 16, 7_900, 5_500},
    {"16 owners with 300 children in every second row each", [{10_000_u32, 1_u32}, {2_u32, 299_u32}] * 16, 11_500, 5_500},
  }.each do |shape, stretches, most, most_of_entries|
    it "reads few rows and entries with #{shape}" do
      table = ListPaceWalk::Table.of(stretches)
      {most, most_of_entries}.zip({true, false}) do |limit, reads_the_row|
        search = ListPaceWalk::Search.new(16, reads_the_row, true)
        search.open(table)
        search.faults.should eq(0)
        search.reads.should be <= limit
      end
    end
  end

  describe "#rows_for_the_scan" do
    it "gives the scan the rows that pay for the search when they are more than a stretch" do
      pace = ListPaceWalk::WalkedPace.new
      pace.rows_for_the_scan(1, true, 0).should eq(0)
      pace.rows_for_the_scan(2, false, 200).should eq(200)
      pace.rows_for_the_scan(2, false, 64).should eq(64)
      pace.rows_for_the_scan(2, false, 3).should eq(64)
    end

    context "at the boundary: match 256" do
      it "gives the match" do
        ListPaceWalk::WalkedPace.new.stretches(40, 256).should be_empty
      end
    end

    context "just past the boundary: match 257" do
      it "looks how close the matches lie" do
        ListPaceWalk::WalkedPace.new.stretches(40, 257).should_not be_empty
        ListPaceWalk::WalkedPace.new.stretches(40, 257).should eq([{257, 64}])
      end
    end
  end

  describe "#stretch_read" do
    # State before: 256 matches and a first look. During: stretches that double,
    # 32 matches after each. After: far matches bring the first state again.
    it "doubles the stretch while matches lie close, and starts again where they do not" do
      pace = ListPaceWalk::WalkedPace.new
      pace.stretches(1, 257_u32 + 2 * 33).should eq([{257, 64}, {290, 128}, {323, 256}])
      # 32 matches far apart end that; the next look comes after 512.
      pace.stretches(5, 33).should eq([{33, 64}])
      pace.stretches(5, 513).should eq([{513, 64}])
      pace.stretches(1, 1_025).should eq([{1_025, 64}])
      pace.stretches(1, 33).should eq([{33, 128}])
    end

    it "changes nothing when no match came before, as after the rows that a search waits for" do
      pace = ListPaceWalk::WalkedPace.new
      pace.stretch_read(500, 500)
      pace.stretches(1, 290).should eq([{257, 64}, {290, 128}])
    end

    it "counts rows, not rowids" do
      # Matches 40 rowids apart, in a table with a row at each tenth rowid: one row in four.
      {10, 11}.map do |rowids_of_a_row|
        pace = ListPaceWalk::WalkedPace.new
        257.times { |index| pace.rows_for_the_scan(index.to_i64 * 4 * 10, true, 0) }
        pace.rowid = 256_i64 * 40 + 64 * rowids_of_a_row - 1
        pace.stretch_read(pace.rowid, 64)
        pace.stretches(1, 33).size
      end.should eq({1, 1})
      pace = ListPaceWalk::WalkedPace.new
      257.times { |index| pace.rows_for_the_scan(index.to_i64 * 40, true, 0) }
      pace.rowid = 256_i64 * 40 + 64 * 9 - 1
      pace.stretch_read(pace.rowid, 64)
      pace.stretches(1, 33).should be_empty
    end

    # 256 matches, then a stretch of 64 rows that lie on 64 rowids. So the matches
    # lie close up to 1,024 rowids. The 32 matches behind the stretch and the
    # distance to the first of them make 33: close up to 132 rowids.
    it "counts each distance between two matches once, in a new pace and in one that starts again" do
      { {1_024, 132, 128}, {1_024, 133, 64}, {1_025, 132, nil} }.each do |first_distance, second_distance, rows|
        pace = ListPaceWalk::WalkedPace.new
        2.times do
          256.times { |rowid| pace.rows_for_the_scan(rowid.to_i64, true, 0).should eq(0) }
          pace.rows_for_the_scan(first_distance.to_i64, true, 0).should eq(64)
          last = first_distance.to_i64 + 63
          pace.stretch_read(last, 64)
          32.times { |index| pace.rows_for_the_scan(last + 1 + index, true, 0).should eq(0) }
          pace.rows_for_the_scan(last + second_distance, true, 0).should eq(rows || 0)
          pace.restart
        end
      end
    end

    it "keeps its length where the next match is not paid for and no match came between" do
      pace = ListPaceWalk::WalkedPace.new
      pace.stretches(1, 257).should eq([{257, 64}])
      pace.rows_for_the_scan(100_000, false, 0).should eq(128)
    end

    # A row lies at each tenth rowid, then at each one. So the matches, 30 rowids
    # apart, lie close at the look and far apart by the rows that the scan has read.
    it "starts with the shortest stretch again where its rows show that the matches lie far apart" do
      pace = ListPaceWalk::WalkedPace.new
      256.times { |index| pace.rows_for_the_scan(index.to_i64 * 30, true, 0).should eq(0) }
      pace.rows_for_the_scan(7_680, true, 0).should eq(64)
      pace.stretch_read(7_680_i64 + 639, 64)
      32.times { |index| pace.rows_for_the_scan(8_349_i64 + index * 30, true, 0).should eq(0) }
      pace.rows_for_the_scan(9_309, true, 0).should eq(128)
      pace.rowid = 9_309_i64 + 127
      pace.stretch_read(pace.rowid, 128)
      pace.stretches(1, 513).should eq([{513, 64}])
    end

    it "looks after 512 matches again once close matches came between far ones" do
      pace = ListPaceWalk::WalkedPace.new
      pace.stretches(40, 257).should eq([{257, 64}])
      pace.stretches(1, 513).should eq([{513, 64}])
      pace.stretches(40, 33).should eq([{33, 64}])
      pace.stretches(40, 513).should eq([{513, 64}])
    end

    context "at the boundary: one match in four rows, the longest look and stretch, the outermost rowids" do
      it "takes the matches as close" do
        ListPaceWalk::WalkedPace.new.stretches(4, 290).should eq([{257, 64}, {290, 128}])
      end

      it "doubles the stretch up to 16,384 rows" do
        rows = ListPaceWalk::WalkedPace.new.stretches(1, 257_u32 + 8 * 33).map(&.last)
        rows.should eq([64, 128, 256, 512, 1_024, 2_048, 4_096, 8_192, 16_384])
      end

      it "doubles the matches between two looks up to 4,096" do
        ListPaceWalk::WalkedPace.new.stretches(40, 257_u32 + 513 + 1_025 + 2_049 + 4_097).map(&.first).should eq([257, 770, 1_795, 3_844, 7_941])
      end

      it "measures from the lowest rowid to the highest, in both directions" do
        { {Int64::MIN, Int64::MAX - 63, Int64::MAX}, {Int64::MAX, Int64::MIN + 63, Int64::MIN} }.each do |first, start, last|
          pace = ListPaceWalk::WalkedPace.new
          pace.rows_for_the_scan(first, true, 0).should eq(0)
          pace.rows_for_the_scan(start, false, 0).should eq(64)
          pace.stretch_read(last, 64)
          # Far apart: the next look comes after 512 matches.
          pace.stretches(1, 513).should eq([{513, 64}])
        end
      end
    end

    context "just past the boundary: one match in five rows, and one step more" do
      it "takes the matches as far apart" do
        ListPaceWalk::WalkedPace.new.stretches(5, 290).should_not eq([{257, 64}, {290, 128}])
        ListPaceWalk::WalkedPace.new.stretches(5, 290).should eq([{257, 64}])
      end

      it "gives 16,384 rows again, not 32,768" do
        rows = ListPaceWalk::WalkedPace.new.stretches(1, 257_u32 + 9 * 33).map(&.last)
        rows.last.should_not eq(32_768)
        rows.last(2).should eq([16_384, 16_384])
      end

      it "looks after 4,096 matches again, not 8,192" do
        matches = ListPaceWalk::WalkedPace.new.stretches(40, 7_941_u32 + 8_193).map(&.first)
        matches[5]?.should_not eq(7_941 + 8_193)
        matches[5..].should eq([7_941 + 4_097])
      end
    end
  end

  describe "#restart" do
    it "gives the next outer row the same steps as a new pace" do
      pace = ListPaceWalk::WalkedPace.new
      before = pace.stretches(1, 600)
      pace.restart
      pace.stretches(1, 600).should eq(before)
    end

    context "at the boundary: one match before the first look" do
      it "looks after 256 matches" do
        pace = ListPaceWalk::WalkedPace.new
        pace.stretches(1, 256).should be_empty
        pace.restart
        pace.stretches(1, 257).should eq([{257, 64}])
      end
    end

    context "just past the boundary: after far matches" do
      it "looks after 256 matches again, not 512" do
        pace = ListPaceWalk::WalkedPace.new
        pace.stretches(40, 257).size.should eq(1)
        pace.restart
        pace.stretches(40, 513).should_not eq([{513, 64}])
        pace.stretches(40, 257).size.should eq(1)
      end
    end
  end
end

describe Grant::SQLiteEngine::Query::ReadBalance do
  # What is owed is four times the reads of the search less five times the reads
  # that the plain plan has for the same rows. So each step that starts within
  # `MOST_OWED` and ends there keeps the promise, whatever came before.
  it "stays within what may be owed in each step, from each amount that may be owed" do
    most = Grant::SQLiteEngine::Query::ReadBalance::MOST_OWED
    steps = 0_u32
    (-400_i64..most).each do |owed|
      (1_u32..16_u32).each do |keys|
        {true, false}.each do |reads_the_row|
          balance = Grant::SQLiteEngine::Query::ReadBalance.new
          # Pays or owes the amount to start with: 4 for a read, 1 back for a row.
          (Math.max(owed, 0) // 4 + 1).times { balance.search_reads }
          balance.plain_reads((balance.owed - owed).to_u32)
          balance.owed.should eq(owed)
          if balance.goes_first?
            keys.times { balance.search_reads }
          elsif balance.allows_a_match?(reads_the_row)
            balance.row_given
            (reads_the_row ? 2 : 1).times { balance.search_reads }
          else
            balance.plain_reads(balance.rows_before(keys))
            keys.times { balance.search_reads }
            balance.goes_first?.should be_true
          end
          balance.owed.should be <= most
          steps += 1
        end
      end
    end
    steps.should eq(593 * 16 * 2)
  end

  it "reads a quarter more than the plain plan and 48 at most, for each row of each answer" do
    runs, answers, faults = ListPaceWalk.walk(Grant::SQLiteEngine::Query::ReadBalance)
    faults.should eq(0)
    {runs, answers}.should eq({3_297_204, 175_041_360})
  end

  {ListPaceWalk::EndlessCredit, ListPaceWalk::UnpaidRows, ListPaceWalk::CarelessBalance, ListPaceWalk::ForgetfulBalance}.each do |broken|
    it "is seen to read too much with #{broken.name.split("::").last}" do
      tables = [ListPaceWalk::Table.of([{1_u32, 10_u32}]), ListPaceWalk::Table.of([{1_u32, 257_u32}])]
      ListPaceWalk.walk(broken, tables)[2].should be > 0
    end
  end

  it "charges nothing for a match whose entry is enough" do
    balance = Grant::SQLiteEngine::Query::ReadBalance.new
    10_000.times do
      balance.allows_a_match?(reads_the_row: false).should be_true
      balance.row_given
      balance.search_reads
    end
    balance.owed.should eq(-10_000)
  end

  it "keeps rare matches in a joined table cheap" do
    # 500 outer rows, each with 1,000 rows of which 2 match, or 50,000 of which 3 do.
    { {500_u32, 2_u32, 25_u32}, {16_000_u32, 3_u32, 1_000_u32} }.each do |gap, matches, gain|
      search = ListPaceWalk::Search.new(3, true, true)
      500.times { search.open(ListPaceWalk::Table.of([{gap, matches}])) }
      search.plain.should be > gain * search.reads
    end
  end

  # The first outer row shows all rows; a delete leaves *rest* for the next ones.
  it "keeps the promise when rows are deleted between two outer rows" do
    dense = ListPaceWalk::Table.of([{1_u32, 3_000_u32}])
    {Grant::SQLiteEngine::Query::ReadBalance, ListPaceWalk::StaleBalance}.map do |balance_type|
      {0_u32, 1_u32, 40_u32}.sum do |rest|
        search = ListPaceWalk::Search.new(3, true, true, balance_type.new)
        search.open(dense)
        search.write
        2_000.times { search.open(ListPaceWalk::Table.new(rest, [] of UInt32)) }
        search.faults
      end > 0
    end.should eq({false, true})
  end

  # The rows before the write can be gone, so they pay for nothing later.
  it "credits a later outer row with the rows since a write alone" do
    balance = Grant::SQLiteEngine::Query::ReadBalance.new
    balance.plain_reads(3_000)
    balance.table_changed
    balance.plain_reads(10)
    balance.next_run
    balance.whole_table_read
    balance.owed.should eq(-3_020)
  end

  it "credits the rows that a search has given to a later outer row" do
    balance = Grant::SQLiteEngine::Query::ReadBalance.new
    balance.row_given
    balance.next_run
    balance.whole_table_read
    balance.owed.should eq(-6)
    # Once, also when the source is asked again after its last row.
    balance.whole_table_read
    balance.owed.should eq(-6)
  end

  it "credits nothing for a whole table of which no row is known, new, started again and after a write" do
    balance = Grant::SQLiteEngine::Query::ReadBalance.new
    balance.whole_table_read
    balance.owed.should eq(0)
    balance.plain_reads(10)
    balance.restart
    balance.whole_table_read
    balance.owed.should eq(0)
    balance.plain_reads(10)
    balance.table_changed
    balance.whole_table_read
    balance.owed.should eq(-10)
  end

  describe "#allows_a_match?" do
    it "gives the first match of a search" do
      {true, false}.each do |reads_the_row|
        Grant::SQLiteEngine::Query::ReadBalance.new.allows_a_match?(reads_the_row).should be_true
      end
    end

    context "at the boundary: 189 owed, or 193 when no row is read" do
      it "gives the match" do
        {true => 189, false => 193}.each do |reads_the_row, owed|
          balance = Grant::SQLiteEngine::Query::ReadBalance.new
          49.times { balance.search_reads }
          balance.plain_reads((196 - owed).to_u32)
          balance.allows_a_match?(reads_the_row).should be_true
        end
      end
    end

    context "just past the boundary: one more" do
      it "leaves the match to the scan" do
        {true => 190, false => 194}.each do |reads_the_row, owed|
          balance = Grant::SQLiteEngine::Query::ReadBalance.new
          49.times { balance.search_reads }
          balance.plain_reads((196 - owed).to_u32)
          balance.allows_a_match?(reads_the_row).should_not be_true
        end
      end
    end
  end

  it "searches first again once a whole table has paid for it" do
    search = ListPaceWalk::Search.new(3, true, true)
    list_of_reads = Array.new(5) do
      before = search.reads
      search.open(ListPaceWalk::Table.new(50_000, [] of UInt32))
      search.reads - before
    end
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
