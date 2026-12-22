module Grant::SQLiteEngine::Query
  # insert.c, xferOptimization: C runs `INSERT INTO t SELECT * FROM s` as a
  # copy of the stored rows when every row of *s* is known to fit *t*. It
  # codes no constraint check then, and so compiles no DEFAULT.
  #
  # C also tries the copy when *t* may be empty (a UNIQUE index, an index
  # without an INTEGER PRIMARY KEY, a conflict policy), but codes the plain
  # INSERT beside it. Those statements compile their DEFAULTs, and are not
  # copies here.
  struct TableCopy
    def initialize(@session : Session, @table : WriteTable, @statement : SQL::Insert, @override : ConflictAction)
    end

    # Whether C compiles the INSERT as a copy alone.
    # collar: none, only InsertPlan calls it; late_programs_differential_spec.cr covers it through SQL
    def only_copies? : Bool
      return false unless @statement.columns.nil? && @statement.returning.nil? && @statement.with_clause.nil?
      return false unless source = source_table
      return false if @table.has_triggers_for?(@session, SQL::TriggerEvent::Insert)
      never_needs_an_empty_table? && same_storage?(source) && same_columns?(source) && indexes_match?(source) && checks_match?(source) &&
        !(@session.foreign_keys? && !@table.list_of_foreign_keys.empty?)
    end

    # The table of a SELECT that is `SELECT * FROM table` and no more.
    # collar: none, only #only_copies? calls it; late_programs_differential_spec.cr covers it through SQL
    private def source_table : WriteTable?
      query = @statement.source || return
      return unless query.with_clause.nil? && query.cores.size == 1 && query.order_by.empty? && query.limit.nil?
      clause = query.cores[0].as?(SQL::SelectClause) || return
      return unless clause.where.nil? && clause.group_by.empty? && !clause.distinct.distinct?
      return unless clause.columns.size == 1 && clause.columns[0].as?(SQL::AllColumns).try(&.table.nil?)
      items = clause.from.try(&.items) || return
      return unless items.size == 1
      reference = items[0].source.as?(SQL::TableReference) || return
      name, schema = reference.name.value, reference.schema.try(&.value)
      return if @session.view(name)
      # The schema table promises no value NOT NULL, which each column that
      # needs its DEFAULT here is.
      return if (Session::MASTER_NAMES + Session::TEMP_MASTER_NAMES).any?(&.compare(name, case_insensitive: true).zero?)
      @session.write_table(name, schema)
    end

    # collar: none, only #only_copies? calls it; late_programs_differential_spec.cr covers it through SQL
    private def never_needs_an_empty_table? : Bool
      return false if @table.without_rowid? || @table.list_of_indexes.any?(&.unique?)
      has_key = !@table.rowid_alias.nil?
      return false unless has_key || @table.list_of_indexes.empty?
      action = StatementJournal.resolved(@override, has_key ? @table.rowid_conflict : nil)
      action.abort? || action.rollback?
    end

    # collar: none, only #only_copies? calls it; late_programs_differential_spec.cr covers it through SQL
    private def same_storage?(source : WriteTable) : Bool
      return false if source.without_rowid? || (source.database.same?(@table.database) && source.table_info.entry.root_page == @table.table_info.entry.root_page)
      return false if @table.definition.strict? && !source.definition.strict?
      source.rowid_alias == @table.rowid_alias && source.list_of_columns.size == @table.list_of_columns.size
    end

    # collar: none, only #only_copies? calls it; late_programs_differential_spec.cr covers it through SQL
    private def same_columns?(source : WriteTable) : Bool
      own, other = @table.table_info, source.table_info
      return false unless own.definition.list_of_columns.map(&.affinity) == other.definition.list_of_columns.map(&.affinity)
      @table.list_of_columns.zip(source.list_of_columns).each_with_index.all? do |(column, from), position|
        own.list_of_collations[position] == other.list_of_collations[position] &&
          column.generated_stored? == from.generated_stored? &&
          same_meaning?(column.generated_expression, from.generated_expression, source) &&
          (column.not_null.nil? || !from.not_null.nil?) &&
          (position == 0 || column.default_text == from.default_text)
      end
    end

    # xferCompatibleIndex, for the indexes of *t*, none of them UNIQUE.
    # collar: none, only #only_copies? calls it; late_programs_differential_spec.cr covers it through SQL
    private def indexes_match?(source : WriteTable) : Bool
      @table.list_of_indexes.all? do |index|
        source.list_of_indexes.any? do |from|
          !from.unique? && index.layout.list_of_key_positions == from.layout.list_of_key_positions &&
            index.layout.comparator.list_of_key_columns == from.layout.comparator.list_of_key_columns &&
            same_meaning?(index.where, from.where, source) &&
            index.list_of_key_expressions.map { |key| meaning(key, @table) } == from.list_of_key_expressions.map { |key| meaning(key, source) }
        end
      end
    end

    # collar: none, only #only_copies? calls it; late_programs_differential_spec.cr covers it through SQL
    private def checks_match?(source : WriteTable) : Bool
      @table.list_of_checks.empty? ||
        @table.list_of_checks.map { |check| meaning(check.expression, @table) } == source.list_of_checks.map { |check| meaning(check.expression, source) }
    end

    # collar: none, only this struct calls it; late_programs_differential_spec.cr covers it through SQL
    private def same_meaning?(one : SQL::Expression?, other : SQL::Expression?, source : WriteTable) : Bool
      return one.nil? && other.nil? if one.nil? || other.nil?
      meaning(one, @table) == meaning(other, source)
    end

    # The tokens of *expression* that sqlite3ExprCompare tells apart: a column
    # of *table* by its position, a function without its case, and one
    # spelling for operators that have several. Literals count as written.
    # collar: none, only this struct calls it; late_programs_differential_spec.cr covers it through SQL
    private def meaning(expression : SQL::Expression, table : WriteTable) : String
      tokens = ConflictTerm.tokens_of(expression, table.name)
      text = tokens.map_with_index do |token, index|
        position = table.table_info.column_index(token) unless tokens[index + 1]? == "("
        case
        when position      then "##{position}"
        when token == "==" then "="
        when token == "<>" then "!="
        else                    token
        end
      end.join('\0')
      SPELLINGS.reduce(text) { |changed, (spelling, common)| changed.gsub(spelling, common) }
    end

    # Spellings of one operator, a NUL between their words.
    SPELLINGS = {
      {"is\0not\0distinct\0from", "is"}, {"is\0distinct\0from", "is\0not"},
      {"is\0not\0null", "notnull"}, {"not\0null", "notnull"}, {"is\0null", "isnull"},
    }
  end
end
