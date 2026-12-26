module Grant::SQLiteEngine::Query
  # Whether C gives a write statement a statement journal
  # (`usesStmtJournal = isMultiWrite && mayAbort`, sqlite3VdbeMakeReady).
  # Without one, a runtime error that is no constraint ABORT (such as
  # "datatype mismatch" for a rowid) leaves the rows the statement already
  # wrote inside an open transaction; with one they are undone.
  # `JournalCoding` works both flags out over every program the statement
  # codes: its own, its triggers' and its foreign key actions'.
  module StatementJournal
    # The action a constraint resolves to: the statement's OR clause, else
    # the constraint's own, else ABORT.
    def self.resolved(override : ConflictAction, own : ConflictAction?) : ConflictAction
      action = override.default? ? (own || ConflictAction::Default) : override
      action.default? ? ConflictAction::Abort : action
    end

    # {isMultiWrite, usesStmtJournal} of an INSERT.
    def self.for_insert(session : Session, table : WriteTable, statement : SQL::Insert, override : ConflictAction,
                        list_of_positions : Array(Int32), several_rows : Bool) : {Bool, Bool}
      coding = JournalCoding.new(session)
      coding.insert(table, statement, override, list_of_positions, several_rows)
      {coding.multi_write?, coding.journal?}
    end

    # usesStmtJournal of an UPDATE that assigns *list_of_changed*.
    def self.for_update(session : Session, table : WriteTable, statement : SQL::Update, override : ConflictAction,
                        list_of_changed : Array(Int32)) : Bool
      coding = JournalCoding.new(session)
      coding.update(table, statement, override, list_of_changed)
      coding.journal?
    end

    # usesStmtJournal of a DELETE.
    def self.for_delete(session : Session, table : WriteTable, statement : SQL::Delete) : Bool
      coding = JournalCoding.new(session)
      coding.delete(table, statement)
      coding.journal?
    end

    # usesStmtJournal of a write of *view* through its INSTEAD OF triggers.
    def self.for_view_write(session : Session, view : ViewInfo, statement : SQL::Statement, override : ConflictAction) : Bool
      coding = JournalCoding.new(session)
      coding.view_write(view, statement, override)
      coding.journal?
    end

    # The position of a source column whose value C ignores, as an earlier or
    # a later one fills the same column.
    NOT_READ = -2

    # *list_of_positions* with `NOT_READ` for each column named again. C keeps
    # the first value of a column (aTabColMap) and the last one of the rowid
    # (ipkColumn), whose position is *rowid* when it has one here.
    def self.leave_out_repeats(list_of_positions : Array(Int32), rowid : Int32?) : Array(Int32)
      list_of_positions.map_with_index do |position, index|
        repeated = if position == rowid
                     !list_of_positions.index(position, index + 1).nil?
                   else
                     list_of_positions.index(position) != index
                   end
        repeated ? NOT_READ : position
      end
    end

    # `leave_out_repeats` of a view's column list, which names no rowid: the
    # place of each name's first mention, `NOT_READ` for the others.
    def self.first_of_each_name(list_of_columns : Array(SQL::Name)) : Array(Int32)
      names = list_of_columns.map(&.value.downcase)
      leave_out_repeats(names.map { |name| names.index!(name) }, nil)
    end

    # The values of the one VALUES row of *statement*, of which C computes only
    # those it stores; nil for a SELECT or several rows.
    def self.single_row(statement : SQL::Insert) : Array(SQL::Expression)?
      cores = statement.source.try(&.cores)
      return unless cores && cores.size == 1
      core = cores[0]
      core.rows[0] if core.is_a?(SQL::ValuesClause) && core.rows.size == 1
    end

    # The position each source column of *statement* fills (-1: the rowid):
    # the columns it names, else every column that is not generated.
    def self.source_positions(table : WriteTable, statement : SQL::Insert) : Array(Int32)
      return [] of Int32 unless statement.source
      columns = statement.columns
      return table.list_of_columns.reject(&.generated?).map(&.position) unless columns
      positions = columns.map { |column| table.table_info.column_index(column.value) || table.rowid_alias || -1 }
      leave_out_repeats(positions, table.rowid_alias || -1)
    end

    # Whether *statement* inserts from a SELECT or more than one VALUES row
    # (pSelect of sqlite3Insert).
    def self.several_rows?(statement : SQL::Insert) : Bool
      source = statement.source
      return false unless source
      !single_values_row?(statement, source)
    end

    # A one-row VALUES without a compound: C inserts it without a
    # statement journal (no isMultiWrite).
    private def self.single_values_row?(statement : SQL::Insert, source : SQL::SelectStatement) : Bool
      source.cores.size == 1 && (core = source.cores[0]).is_a?(SQL::ValuesClause) && core.rows.size == 1 &&
        statement.with_clause.nil? && source.with_clause.nil?
    end

    # Whether C codes a REPLACE delete (sqlite3GenerateConstraintChecks
    # with sqlite3GenerateRowDelete) for an UPDATE that changes the columns
    # *list_of_changed*: the rowid's REPLACE when the rowid changes, a unique
    # index's REPLACE when update.c visits the index (aRegIdx).
    def self.update_codes_replace?(session : Session, table : WriteTable, statement : SQL::Update, override : ConflictAction,
                                   list_of_changed : Array(Int32)) : Bool
      rowid_changed = list_of_changed.includes?(-1) || table.rowid_alias.try { |position| list_of_changed.includes?(position) } || false
      return true if rowid_changed && !table.without_rowid? && resolved(override, table.rowid_conflict).replace?
      every_index = rowid_changed || UpdateChanges.new(session, table, list_of_changed).foreign_key_requirement(session).delete_first?
      changed_names = list_of_changed.compact_map { |position| position >= 0 ? table.list_of_columns[position].column_name.downcase : nil }
      table.list_of_indexes.any? do |rule|
        next false unless rule.unique? && resolved(override, rule.conflict).replace?
        next true if every_index || rule.layout.list_of_key_positions.any? { |position| list_of_changed.includes?(position) }
        where = rule.where
        !where.nil? && mentions_any?(where.to_sql, changed_names)
      end
    end

    # Whether C visits an UPDATE's rows in rowid order: unless it runs
    # one-pass over its scan (ONEPASS_MULTI), it collects the rowids in an
    # ephemeral table first. One-pass needs no RETURNING (a trigger), no
    # FROM, no foreign key work, no rowid change, no REPLACE, no subquery
    # in WHERE, and a scan index the statement does not change.
    def self.update_in_rowid_order?(session : Session, table : WriteTable, statement : SQL::Update,
                                    override : ConflictAction, list_of_changed : Array(Int32), scan_index_root : UInt32?) : Bool
      return true unless statement.returning.nil? && statement.from.nil?
      return true if list_of_changed.includes?(-1) || table.rowid_alias.try { |position| list_of_changed.includes?(position) }
      return true if override.replace? || table.rowid_conflict.replace? || table.list_of_indexes.any?(&.conflict.replace?)
      if session.foreign_keys?
        child = table.list_of_foreign_keys.any? { |rule| rule.list_of_child_positions.any? { |position| list_of_changed.includes?(position) } }
        return true if child || !session.list_of_child_tables(table).empty?
      end
      where = statement.where
      return true if where && TextScan.contains_word?(where.to_sql, "SELECT")
      return false unless scan_index_root
      table.list_of_indexes.any? do |rule|
        rule.layout.entry.root_page == scan_index_root &&
          rule.layout.list_of_key_positions.any? { |position| list_of_changed.includes?(position) }
      end
    end

    # Whether C visits a DELETE's rows in rowid order (a RowSet) rather
    # than one-pass over its scan: triggers (RETURNING), foreign key work
    # and subqueries in WHERE take the two-pass path.
    def self.delete_in_rowid_order?(session : Session, table : WriteTable, statement : SQL::Delete) : Bool
      return true unless statement.returning.nil?
      return true if foreign_keys_required?(session, table)
      where = statement.where
      !where.nil? && TextScan.contains_word?(where.to_sql, "SELECT")
    end

    # sqlite3FkRequired(pTab, 0, 0): deleting a row of *table* runs foreign
    # key actions or checks, so a REPLACE of its rowid deletes the old row
    # as a separate write.
    private def self.foreign_keys_required?(session : Session, table : WriteTable) : Bool
      session.foreign_keys? && (!table.list_of_foreign_keys.empty? || !session.list_of_child_tables(table).empty?)
    end

    private def self.mentions_any?(text : String, names : Array(String)) : Bool
      lowered = text.downcase
      names.any? { |name| TextScan.contains_word?(lowered, name, case_insensitive: false) }
    end
  end
end
