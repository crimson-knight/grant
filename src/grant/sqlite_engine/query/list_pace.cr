module Grant::SQLiteEngine::Query
  # How far a search for the values of a list may go beside the plan that the
  # statement has without it, the plain plan. Each decision is a function of
  # numbers only, so list_pace_spec.cr walks every pattern of matches in memory.
  module ListPace
    # The most keys that are searched side by side, one cursor for each.
    FEW_KEYS = 16_u32

    # The plain plan reads this many rows for each step that a search takes, so a
    # search that turns out useless adds a quarter at most.
    ROWS_FOR_A_STEP = 4_u32

    # The rows between two turns of the search: the fewest and the most.
    FIRST_ROWS_OF_A_TURN =  16_u32
    LAST_ROWS_OF_A_TURN  = 256_u32

    # The rows of the plain plan before a search for *keys* keys takes its first
    # turn, in which it can end when each key has one row at most.
    def self.rows_before_first_turn(keys : UInt32) : UInt32
      (keys + 1) * ROWS_FOR_A_STEP
    end

    # The rows of the plain plan before the next turn, when it has read *rows*.
    def self.rows_before_next_turn(rows : UInt64) : UInt32
      (rows // 2).clamp(FIRST_ROWS_OF_A_TURN.to_u64, LAST_ROWS_OF_A_TURN.to_u64).to_u32
    end

    # The steps a search may take now, after *steps* steps, when the plain plan
    # has read *rows* rows.
    def self.steps_allowed(rows : UInt64, steps : UInt64) : UInt64
      wanted = rows // ROWS_FOR_A_STEP
      wanted > steps ? wanted - steps : 0_u64
    end
  end

  # When a search in rowid order leaves a stretch of the table to the scan. An
  # index is quicker while most rows do not match. Where at least one row in
  # `SPARSE_ROWS` does, reading each row costs less than finding each match.
  class DensityPace
    # What to do with a match of the search.
    enum Moment : UInt8
      Go
      # Remember its rowid: the measure starts here.
      Mark
      # Count the rows since the mark.
      Measure
    end

    SPARSE_ROWS = 4_u32
    # The matches that one measure spans.
    MEASURED_MATCHES = 16_u32
    # The matches before the first measure.
    FIRST_MEASURE = 64_u32
    # The most matches between two measures.
    LAST_MEASURE = 4_096_u32
    # The rows that the scan reads at a stretch: the first and the longest.
    FIRST_STRETCH =    256_u32
    LAST_STRETCH  = 16_384_u32

    # The most rows from the mark to the match that is measured, when the
    # matches are dense.
    DENSE_ROWS = MEASURED_MATCHES * SPARSE_ROWS

    @matches = 0_u32
    @measure_at = FIRST_MEASURE
    @interval = FIRST_MEASURE
    @stretch = FIRST_STRETCH

    def restart : Nil
      @matches = 0_u32
      @measure_at = FIRST_MEASURE
      @interval = FIRST_MEASURE
      @stretch = FIRST_STRETCH
    end

    # Counts one match of the search.
    def next_match : Moment
      @matches += 1
      return Moment::Measure if @matches == @measure_at
      @matches + MEASURED_MATCHES == @measure_at ? Moment::Mark : Moment::Go
    end

    # The matches lie far apart: the search goes on, and measures half as often.
    def sparse : Nil
      @matches = 0_u32
      @interval = Math.min(@interval * 2, LAST_MEASURE)
      @measure_at = @interval
      @stretch = FIRST_STRETCH
    end

    # The matches lie close: the rows that the scan reads now, twice as many as
    # the last time.
    def dense : UInt32
      rows = @stretch
      @matches = 0_u32
      @interval = FIRST_MEASURE
      @measure_at = FIRST_MEASURE
      @stretch = Math.min(rows * 2, LAST_STRETCH)
      rows
    end
  end
end
