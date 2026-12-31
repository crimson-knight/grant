module Grant::SQLiteEngine::Query
  # How far a search for the values of a list may go beside the plan that the
  # statement has without it, the plain plan. Each decision is a function of
  # numbers only, so list_pace_spec.cr walks every pattern of matches in memory.
  module ListPace
    # The most keys that are searched side by side, one cursor for each.
    FEW_KEYS = 16_u32

    # The rows between two turns of the search: the fewest and the most.
    FIRST_ROWS_OF_A_TURN =  16_u32
    LAST_ROWS_OF_A_TURN  = 256_u32

    # The rows of the plain plan before the next turn, when it has read *rows*.
    def self.rows_before_next_turn(rows : UInt64) : UInt32
      (rows // 2).clamp(FIRST_ROWS_OF_A_TURN.to_u64, LAST_ROWS_OF_A_TURN.to_u64).to_u32
    end
  end

  # What the searches of one source have read in a statement, against the rows
  # that the plain plan reads for the same answer. A subquery or a joined table
  # is read once for each outer row, so a few reads too many would add up there.
  #
  # A read of the search costs `ROWS_FOR_A_READ`. A row that the plain plan reads
  # pays one back. So while nothing is owed, the statement reads a quarter more
  # than the plain plan at most.
  class ReadBalance
    ROWS_FOR_A_READ = 4_i64

    # What the searches have cost and no row has paid for yet; below zero: what
    # they may still cost.
    getter owed = 0_i64
    @rows_of_this_run = 0_i64
    @most_rows_of_a_run = 0_i64

    # Starts again for another run of the statement.
    def restart : Nil
      @owed = @rows_of_this_run = @most_rows_of_a_run = 0_i64
    end

    # The source is opened for its next outer row.
    def next_run : Nil
      @rows_of_this_run = 0_i64
    end

    # Whether a search for a few keys may come before the plain plan. The first
    # one of a statement always may.
    def goes_first? : Bool
      @owed <= 0
    end

    # The rows that the plain plan reads before a search of *reads* reads is paid
    # for, with all that is owed.
    def rows_before(reads : UInt32) : UInt32
      Math.min(Math.max(@owed, 0_i64) + ROWS_FOR_A_READ * reads, UInt32::MAX.to_i64 - 1).to_u32
    end

    # The search has read one entry or row.
    def search_reads : Nil
      @owed += ROWS_FOR_A_READ
    end

    # The plain plan has read *count* rows.
    def plain_reads(count : UInt32) : Nil
      @owed -= count
      count_rows(count.to_i64)
    end

    # The search gives a row with its last read, which the plain plan reads too.
    def row_given : Nil
      @owed -= ROWS_FOR_A_READ + 1
      count_rows(1_i64)
    end

    # The search is at the end, where the plain plan has read the whole table: at
    # least the rows that an earlier run has shown.
    def whole_table_read : Nil
      @owed -= @most_rows_of_a_run - @rows_of_this_run
      @rows_of_this_run = @most_rows_of_a_run
    end

    # Whether the search may read on beside the plain plan.
    def allows_a_read? : Bool
      @owed <= -ROWS_FOR_A_READ
    end

    private def count_rows(count : Int64) : Nil
      @rows_of_this_run += count
      @most_rows_of_a_run = Math.max(@most_rows_of_a_run, @rows_of_this_run)
    end
  end

  # When a search in rowid order leaves a stretch of the table to the scan. An
  # index is quicker while most rows do not match. Where at least one row in
  # `SPARSE_ROWS` does, reading each row costs less than finding each match.
  class DensityPace
    SPARSE_ROWS = 4_u32
    # The matches that one measure spans.
    MEASURED_MATCHES = 16_u32
    # The matches before the first measure: enough to pay for it (`ReadBalance`).
    FIRST_MEASURE = 256_u32
    # The matches between a stretch and the next measure. The search finds each
    # of them, at the price of many rows of a scan, so they are few.
    AFTER_STRETCH = 32_u32
    # The most matches between two measures.
    LAST_MEASURE = 4_096_u32
    # The rows that the scan reads at a stretch: the first and the longest.
    FIRST_STRETCH =    256_u32
    LAST_STRETCH  = 16_384_u32

    # The most rows from the mark to the match that is measured, when the
    # matches are dense.
    DENSE_ROWS = MEASURED_MATCHES * SPARSE_ROWS

    @matches = 0_u32
    # The place of the match at which the measure starts.
    @mark = 0_i64
    @measure_at = FIRST_MEASURE
    @interval = FIRST_MEASURE
    @stretch = FIRST_STRETCH

    def restart : Nil
      @matches = 0_u32
      @measure_at = FIRST_MEASURE
      @interval = FIRST_MEASURE
      @stretch = FIRST_STRETCH
    end

    # The step of the search for one match at *place*: the rows that the scan
    # reads from there on, 0 when the search goes on. The block gives the rows
    # from the place of an earlier match to this one; it is asked when a measure
    # is due, and more than `DENSE_ROWS` rows need not be told apart.
    def rows_for_the_scan(place : Int64, & : Int64 -> UInt32) : UInt32
      @matches += 1
      @mark = place if @matches + MEASURED_MATCHES == @measure_at
      return 0_u32 unless @matches == @measure_at
      (yield @mark) <= DENSE_ROWS ? dense : sparse
    end

    # The matches lie far apart: the search goes on, and measures half as often.
    # collar: none, only #rows_for_the_scan calls it; its examples in list_pace_spec.cr cover it
    private def sparse : UInt32
      @matches = 0_u32
      @interval = Math.min(@interval * 2, LAST_MEASURE)
      @measure_at = @interval
      @stretch = FIRST_STRETCH
      0_u32
    end

    # The matches lie close: the rows that the scan reads now, twice as many as
    # the last time.
    # collar: none, only #rows_for_the_scan calls it; its examples in list_pace_spec.cr cover it
    private def dense : UInt32
      rows = @stretch
      @matches = 0_u32
      @interval = FIRST_MEASURE
      @measure_at = AFTER_STRETCH
      @stretch = Math.min(rows * 2, LAST_STRETCH)
      rows
    end
  end
end
