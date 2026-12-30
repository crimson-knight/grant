module Grant::SQLiteEngine::Query
  # Reads from a statement and its table the facts `RowTiming` decides by.
  module RowTimingFacts
    # The facts of an UPDATE whose SET list makes *changes* and that finds
    # its rows through the b-tree at *scanned_index_root* (nil: the table's
    # own). *override* is the conflict action its OR clause gives.
    def self.of_update(session : Session, table : WriteTable, statement : SQL::Update, override : ConflictAction,
                       changes : UpdateChanges, scanned_index_root : UInt32?) : UpdateFact
      requirement = changes.foreign_key_requirement(session)
      names = statement.assignments.flat_map(&.columns).map(&.value)
      fires_trigger = !statement.returning.nil? ||
                      table.list_of_triggers(session).any? { |trigger| trigger.event.update? && trigger.fires_for?(names) }
      facts = UpdateFact::None
      facts |= UpdateFact::ComputesFromJoin if statement.from
      facts |= UpdateFact::FiresTrigger if fires_trigger
      facts |= UpdateFact::NeedsForeignKeyWork unless requirement.none?
      facts |= UpdateFact::ChangesKey if changes.changes_key?
      facts |= UpdateFact::ReplacesRows if replaces_rows?(table, override, changes)
      facts |= UpdateFact::WhereHasSubquery if statement.where.try { |where| subquery?(where) }
      facts |= UpdateFact::ChangesScannedIndex if scanned_index_root && changes_index?(session, table, changes, scanned_index_root)
      facts
    end

    # The facts of an INSERT; *reads_target* says whether its compiled source
    # reads *table*.
    def self.of_insert(session : Session, table : WriteTable, statement : SQL::Insert, reads_target : Bool) : InsertFact
      list_of_triggers = table.list_of_triggers(session)
      facts = InsertFact::None
      facts |= InsertFact::GivesSeveralRows if StatementJournal.several_rows?(statement)
      facts |= InsertFact::FiresTrigger if statement.returning || list_of_triggers.any?(&.event.insert?)
      facts |= InsertFact::SourceReadsTarget if reads_target
      facts |= InsertFact::ChangesOtherTables if changes_other_tables?(session, table)
      facts
    end

    # Whether inserting into *table* can write rows of other tables: a
    # foreign key action of a child table, or an UPDATE or DELETE trigger.
    def self.changes_other_tables?(session : Session, table : WriteTable) : Bool
      return true if session.foreign_keys? && !session.list_of_child_tables(table).empty?
      table.list_of_triggers(session).any? { |trigger| !trigger.event.insert? }
    end

    # Whether *expression* holds a subquery: `(SELECT ...)`, EXISTS, or IN
    # over a SELECT or a table.
    def self.subquery?(expression : SQL::Expression) : Bool
      return true if expression.is_a?(SQL::ScalarSubquery | SQL::Exists | SQL::InSelect | SQL::InTable)
      ParameterScan::Walker.children(expression).any? { |child| subquery?(child) }
    end

    # bReplace. An OR clause counts for every key; a key's own ON CONFLICT
    # REPLACE counts without one, when the SET list changes the key.
    # collar: none, .of_update calls it; the row timing walk of row_timing_spec.cr covers it
    private def self.replaces_rows?(table : WriteTable, override : ConflictAction, changes : UpdateChanges) : Bool
      return true if override.replace?
      override.default? && table.list_of_indexes.any? { |rule| rule.conflict.replace? && changes.changes_key_of?(rule) }
    end

    # collar: none, .of_update calls it; the row timing walk of row_timing_spec.cr covers it
    private def self.changes_index?(session : Session, table : WriteTable, changes : UpdateChanges, root : UInt32) : Bool
      table.list_of_indexes.any? { |rule| rule.layout.entry.root_page == root && changes.visits_index?(session, rule) }
    end
  end
end
