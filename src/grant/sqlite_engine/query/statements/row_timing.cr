module Grant::SQLiteEngine::Query
  # What an UPDATE is, as far as it decides when C computes its values and
  # in which order it writes its rows (sqlite3Update).
  @[Flags]
  enum UpdateFact : UInt8
    # It has a FROM clause.
    ComputesFromJoin
    # An UPDATE trigger of the table fires for it, or it has RETURNING,
    # which C codes as a trigger.
    FiresTrigger
    # It assigns a child or parent column of a foreign key while PRAGMA
    # foreign_keys is on (sqlite3FkRequired).
    NeedsForeignKeyWork
    # It assigns the rowid, or a PRIMARY KEY column of a WITHOUT ROWID table
    # (chngKey).
    ChangesKey
    # A conflict can replace other rows: OR REPLACE, or without an OR clause
    # a unique key it assigns that is declared ON CONFLICT REPLACE
    # (bReplace).
    ReplacesRows
    # Its WHERE holds a subquery (EP_Subquery).
    WhereHasSubquery
    # It scans an index whose entries it changes (aToOpen).
    ChangesScannedIndex
  end

  # What an INSERT is, as far as it decides when C reads its source
  # (sqlite3Insert).
  @[Flags]
  enum InsertFact : UInt8
    # Its source is a SELECT or more than one VALUES row.
    GivesSeveralRows
    # The table has an INSERT trigger, or the statement has RETURNING.
    FiresTrigger
    # The source opens the table written, or one of its indexes, anywhere:
    # through a view, a WITH, a subquery or IN too (readsTable).
    SourceReadsTarget
    # Inserting a row can write rows of other tables: a foreign key action,
    # or the UPDATE and DELETE triggers that an upsert or a REPLACE fires.
    ChangesOtherTables
  end

  # What a rule of `RowTiming` asks for.
  enum RowTimingEffect : UInt8
    # The values the first pass computed are the ones written.
    KeepsFirstValues
    # Every row is found before the first is written, and the rows are
    # written in key order.
    CollectsKeysFirst
    # Every source row is read before the first is inserted.
    StoresSourceFirst
    # The source waits between two rows while the insert writes the tables
    # it reads.
    KeepsPlace
  end

  # One rule of `RowTiming`: when a statement has all of *facts*, *effect*
  # follows. *words* says it as a sentence.
  record RowTimingRule(Fact), words : String, facts : Fact, effect : RowTimingEffect do
    # Whether *given* has every fact the rule names.
    def applies_to?(given : Fact) : Bool
      (given & @facts) == @facts
    end
  end

  # When a write reads and computes its rows. Without a rule against it, C
  # does all of its work for one row before it looks at the next: it finds
  # the row, computes its values from the tables as they are then, and
  # writes it. These rules are the only exceptions; `UpdatePlan` and
  # `InsertPlan` decide through them, and the row timing walk of
  # row_timing_spec.cr proves them.
  module RowTiming
    # The exceptions of an UPDATE. All but the first keep C from its one-pass
    # strategy (ONEPASS_MULTI).
    UPDATE_RULES = [
      RowTimingRule.new("An UPDATE ... FROM writes the values its first pass computed.",
        UpdateFact::ComputesFromJoin, RowTimingEffect::KeepsFirstValues),
      RowTimingRule.new("An UPDATE ... FROM finds every row before it writes one.",
        UpdateFact::ComputesFromJoin, RowTimingEffect::CollectsKeysFirst),
      RowTimingRule.new("An UPDATE that fires a trigger finds every row before it writes one.",
        UpdateFact::FiresTrigger, RowTimingEffect::CollectsKeysFirst),
      RowTimingRule.new("An UPDATE with foreign key work finds every row before it writes one.",
        UpdateFact::NeedsForeignKeyWork, RowTimingEffect::CollectsKeysFirst),
      RowTimingRule.new("An UPDATE that moves rows to other keys finds every row before it writes one.",
        UpdateFact::ChangesKey, RowTimingEffect::CollectsKeysFirst),
      RowTimingRule.new("An UPDATE that can replace rows finds every row before it writes one.",
        UpdateFact::ReplacesRows, RowTimingEffect::CollectsKeysFirst),
      RowTimingRule.new("An UPDATE with a subquery in WHERE finds every row before it writes one.",
        UpdateFact::WhereHasSubquery, RowTimingEffect::CollectsKeysFirst),
      RowTimingRule.new("An UPDATE that changes the index it scans finds every row before it writes one.",
        UpdateFact::ChangesScannedIndex, RowTimingEffect::CollectsKeysFirst),
    ]

    # The exceptions of an INSERT.
    INSERT_RULES = [
      RowTimingRule.new("An INSERT of several rows that fires a trigger reads its whole source first.",
        InsertFact::GivesSeveralRows | InsertFact::FiresTrigger, RowTimingEffect::StoresSourceFirst),
      RowTimingRule.new("An INSERT of several rows that reads its own table reads its whole source first.",
        InsertFact::GivesSeveralRows | InsertFact::SourceReadsTarget, RowTimingEffect::StoresSourceFirst),
      RowTimingRule.new("An INSERT that changes other tables keeps the place of the source it is still reading.",
        InsertFact::GivesSeveralRows | InsertFact::ChangesOtherTables, RowTimingEffect::KeepsPlace),
    ]

    # Whether one of *list_of_rules* gives *facts* the effect *effect*.
    def self.any?(list_of_rules : Array(RowTimingRule(Fact)), facts : Fact, effect : RowTimingEffect) : Bool forall Fact
      list_of_rules.any? { |rule| rule.effect == effect && rule.applies_to?(facts) }
    end
  end

  # When the SET list of an UPDATE is computed.
  enum ValueMoment : UInt8
    # While its row is written, from the tables as they are then.
    WhenTheRowIsWritten
    # In the first pass, before the first write.
    InTheFirstPass
  end

  # The rows of an UPDATE are written in the order of their rowid, or of the
  # PRIMARY KEY of a WITHOUT ROWID table.
  record KeyOrder

  # The rows of an UPDATE are written in the order of the b-tree the scan
  # reads them through: *index_root* is the root page of an index, or nil for
  # the table's own.
  record ScanOrder, index_root : UInt32?

  alias RowOrder = KeyOrder | ScanOrder

  # When an UPDATE computes its values, and the order it writes its rows in.
  struct UpdateTiming
    getter values : ValueMoment
    getter order : RowOrder

    def initialize(@values : ValueMoment, @order : RowOrder)
    end

    # The timing of an UPDATE with *facts* that finds its rows through the
    # b-tree at *scanned_index_root* (nil: the table's own).
    def self.for(facts : UpdateFact, scanned_index_root : UInt32? = nil,
                 list_of_rules : Array(RowTimingRule(UpdateFact)) = RowTiming::UPDATE_RULES) : UpdateTiming
      first = RowTiming.any?(list_of_rules, facts, RowTimingEffect::KeepsFirstValues)
      collects = RowTiming.any?(list_of_rules, facts, RowTimingEffect::CollectsKeysFirst)
      new(first ? ValueMoment::InTheFirstPass : ValueMoment::WhenTheRowIsWritten,
        collects ? KeyOrder.new : ScanOrder.new(scanned_index_root))
    end

    # Whether a WHERE that fails for a row fails the statement only after the
    # rows found before it are written, whose own failures come first.
    def writes_rows_before_a_failed_where? : Bool
      @order.is_a?(ScanOrder)
    end
  end

  # When an INSERT reads its source.
  struct InsertTiming
    # Whether every source row is read before the first is inserted.
    getter? stores_source_first : Bool
    # Whether the open source gives up its pages for each insert and finds
    # its place again after it.
    getter? keeps_place : Bool

    def initialize(@stores_source_first : Bool, @keeps_place : Bool)
    end

    # The timing of an INSERT with *facts*.
    def self.for(facts : InsertFact,
                 list_of_rules : Array(RowTimingRule(InsertFact)) = RowTiming::INSERT_RULES) : InsertTiming
      stores = RowTiming.any?(list_of_rules, facts, RowTimingEffect::StoresSourceFirst)
      new(stores, !stores && RowTiming.any?(list_of_rules, facts, RowTimingEffect::KeepsPlace))
    end
  end
end
