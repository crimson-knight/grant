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
  # A read is one entry of an index or one row of a table.
  #
  # A read of the search costs `ROWS_FOR_A_READ`. A row that the plain plan reads
  # pays one back. So while nothing is owed, the statement reads a quarter more
  # than the plain plan at most, and never more than `MOST_READS_AHEAD` over that.
  class ReadBalance
    ROWS_FOR_A_READ = 4_i64
    # The reads that no row has paid for yet, at most: 16 whole keys, each with
    # its entry, the entry behind it and its row.
    MOST_READS_AHEAD = 48_u32
    MOST_OWED        = ROWS_FOR_A_READ * MOST_READS_AHEAD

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

    # Whether a search in rowid order may give its match and read the entry behind
    # it. With *reads_the_row* it reads the row too, where the plain plan has that
    # one read alone.
    def allows_a_match?(reads_the_row : Bool) : Bool
      cost = reads_the_row ? 2 * ROWS_FOR_A_READ : ROWS_FOR_A_READ
      @owed + cost - (ROWS_FOR_A_READ + 1) <= MOST_OWED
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

    # Another statement has written. It can have deleted rows, so an earlier run no
    # longer shows how many the plain plan reads.
    def table_changed : Nil
      @rows_of_this_run = @most_rows_of_a_run = 0_i64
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

  # When a search in rowid order leaves a stretch of the table to the scan: once
  # its reads are not paid for (`ReadBalance`), and now and then to see how close
  # the matches lie. An index is quicker while most rows do not match. Where at
  # least one row in `SPARSE_ROWS` does, reading each row costs less than finding
  # each match, so the scan gets longer and longer stretches there. The length is
  # a matter of time only: the balance keeps the limit on the reads.
  class DensityPace
    SPARSE_ROWS = 4_u32
    # The matches before the first stretch when each one is paid for.
    FIRST_LOOK = 256_u32
    # The matches after a stretch where they lie close. The search finds each of
    # them, at the price of many rows of a scan, so they are few.
    AFTER_CLOSE_MATCHES = 32_u32
    # The most matches between two stretches when each one is paid for.
    LAST_LOOK = 4_096_u32
    # The rows that the scan reads at a stretch: the first and the longest.
    FIRST_STRETCH =     64_u32
    LAST_STRETCH  = 16_384_u32

    # The distances between matches since the last stretch, that from its last row
    # to the first match among them.
    @distances = 0_u32
    # The rowids where the distances begin and where the next stretch starts.
    @first = 0_i64
    @start = 0_i64
    # The matches that the search has given since the last stretch.
    @matches = 0_u32
    # The last stretch: its rows, and the rowids that they lie on. 0: none yet.
    @rows = 0_u32
    @rowids = 0_u128
    @next_look = FIRST_LOOK
    @interval = FIRST_LOOK
    @stretch = FIRST_STRETCH

    def restart : Nil
      @matches = @distances = @rows = 0_u32
      @next_look = FIRST_LOOK
      @interval = FIRST_LOOK
      @stretch = FIRST_STRETCH
    end

    # The step of the search for its match at *rowid*: the rows that the scan reads
    # from there on, 0 when the search gives it. *is_paid*: the search may go on;
    # otherwise the scan reads *rows_to_pay* at least.
    def rows_for_the_scan(rowid : Int64, is_paid : Bool, rows_to_pay : UInt32) : UInt32
      @first = rowid if @matches == 0 && @rows == 0
      if is_paid && @matches < @next_look
        @matches += 1
        @distances += 1
        return 0_u32
      end
      @start = rowid
      # A long stretch goes on only where the matches still lie close.
      @stretch = FIRST_STRETCH if @rows > 0 && @matches > 0 && !matches_lie_close?
      is_paid ? @stretch : Math.max(@stretch, rows_to_pay)
    end

    # The scan has read a stretch of *rows* rows, the last one at *rowid*. It shows
    # how many rows lie on a stretch of rowids, and so between two matches of the
    # search before it, without a read.
    def stretch_read(rowid : Int64, rows : UInt32) : Nil
      if @matches > 0
        @rows = rows
        @rowids = distance(@start, rowid) + 1
        matches_lie_close? ? after_close_matches : after_far_matches
        # The next distance is the one from this stretch to the match behind it.
        @distances = 1_u32
        @first = rowid
      end
      @matches = 0_u32
    end

    # Whether at least one row in `SPARSE_ROWS` was a match since the last stretch.
    # collar: none, only the two methods above ask it; "one match in four rows" and "one match in five rows" in list_pace_spec.cr cover it
    private def matches_lie_close? : Bool
      distance(@first, @start) * @rows <= @rowids * @distances * SPARSE_ROWS
    end

    # collar: none, only #stretch_read and its question ask it; "measures from the lowest rowid to the highest, in both directions" in list_pace_spec.cr covers it
    private def distance(left : Int64, right : Int64) : UInt128
      (left.to_i128 - right).abs.to_u128
    end

    # collar: none, only #stretch_read calls it; its examples in list_pace_spec.cr cover it
    private def after_close_matches : Nil
      @interval = FIRST_LOOK
      @next_look = AFTER_CLOSE_MATCHES
      @stretch = Math.min(@stretch * 2, LAST_STRETCH)
    end

    # collar: none, only #stretch_read calls it; its examples in list_pace_spec.cr cover it
    private def after_far_matches : Nil
      @interval = Math.min(@interval * 2, LAST_LOOK)
      @next_look = @interval
      @stretch = FIRST_STRETCH
    end
  end
end
