module Grant::SQLiteEngine::Query
  # Whether it is certain that Grant writes an UPDATE's rows in the order C
  # does. A value that reads rows written before depends on it.
  #
  # C collects the keys first and writes in rowid (or primary key) order,
  # whatever index it read, when the key moves, a REPLACE may delete a row,
  # foreign keys need work, WHERE holds a subquery, or the UPDATE changes the
  # index it scans (sqlite3Update, ONEPASS_OFF). Otherwise it writes in the
  # order of its scan, so the scan must be certain: the table itself when no
  # index is of use, or the one index a simple WHERE names.
  class UpdateVisitingOrder
    # The comparisons one index scan answers, in ascending key order.
    RANGE_OPERATORS = {SQL::BinaryOperator::Equal, SQL::BinaryOperator::DoubleEqual, SQL::BinaryOperator::Less, SQL::BinaryOperator::LessOrEqual,
                       SQL::BinaryOperator::Greater, SQL::BinaryOperator::GreaterOrEqual}

    # *list_of_changed* holds the positions the SET list assigns (-1: the rowid).
    def self.certain?(session : Session, table : WriteTable, statement : SQL::Update, override : ConflictAction,
                      list_of_changed : Array(Int32)) : Bool
      return true if StatementJournal.update_in_rowid_order?(session, table, statement, override, list_of_changed, nil)
      new(table, statement, list_of_changed).scan_certain?
    end

    def initialize(@table : WriteTable, @statement : SQL::Update, @list_of_changed : Array(Int32))
      @table_name = @statement.table.alias_name.try(&.value) || @table.name
    end

    # Whether C's scan is known: every index it could read either is changed,
    # which makes the UPDATE write in rowid order, or is the only one left and
    # answers the whole WHERE.
    def scan_certain? : Bool
      return false if @statement.indexed_by
      return true if @statement.not_indexed && !@table.without_rowid?
      # C scans any narrower index of a WITHOUT ROWID table (#369).
      return @table.list_of_indexes.all? { |rule| changed?(rule) } if @table.without_rowid?
      candidates = @table.list_of_indexes.select { |rule| !changed?(rule) && of_use?(rule) }
      return true if candidates.empty?
      candidates.size == 1 && answers_where?(candidates[0])
    end

    private def changed?(rule : IndexRule) : Bool
      rule.layout.list_of_key_positions.any? { |position| position >= 0 && @list_of_changed.includes?(position) }
    end

    # Whether the planner may read *rule*'s index: it is partial, holds an
    # expression, or the WHERE mentions one of its columns. C never scans a
    # whole index of a rowid table for an UPDATE because it holds every
    # column read (whereLoopAddBtree, WHERE_ONEPASS_DESIRED).
    private def of_use?(rule : IndexRule) : Bool
      return true if rule.where || !rule.list_of_key_expressions.empty?
      return false unless where = @statement.where
      text = where.to_sql.downcase
      rule.layout.list_of_key_positions.any? do |position|
        TextScan.contains_word?(text, @table.list_of_columns[position].column_name.downcase, case_insensitive: false)
      end
    end

    # Whether the WHERE is only comparisons of *rule*'s first column, an
    # ascending one, with constants.
    private def answers_where?(rule : IndexRule) : Bool
      where = @statement.where
      return false unless where && rule.where.nil? && rule.list_of_key_expressions.empty?
      position = rule.layout.list_of_key_positions[0]
      key = rule.layout.comparator.list_of_key_columns[0]
      return false if key.descending || key.collation != @table.table_info.list_of_collations[position]
      compares_with_constants?(where, position)
    end

    private def compares_with_constants?(where : SQL::Expression, position : Int32) : Bool
      case where
      when SQL::BinaryOperation
        return compares_with_constants?(where.left, position) && compares_with_constants?(where.right, position) if where.operator.and?
        return false unless RANGE_OPERATORS.includes?(where.operator)
        (column?(where.left, position) && constant?(where.right)) || (constant?(where.left) && column?(where.right, position))
      when SQL::Between
        !where.negated && column?(where.operand, position) && constant?(where.low) && constant?(where.high)
      else false
      end
    end

    private def constant?(value : SQL::Expression) : Bool
      value = value.operand if value.is_a?(SQL::UnaryOperation) && value.operator.negate?
      return true if value.is_a?(SQL::Parameter)
      value.is_a?(SQL::Literal) && (value.kind.integer? || value.kind.float? || value.kind.string? || value.kind.blob?)
    end

    private def column?(value : SQL::Expression, position : Int32) : Bool
      value.is_a?(SQL::ColumnReference) && own_position(value) == position
    end

    # The position of the row's column *value* names, or nil.
    private def own_position(value : SQL::ColumnReference) : Int32?
      return if (qualifier = value.table) && !qualifier.same?(@table_name)
      @table.table_info.column_index(value.column.value)
    end
  end
end
