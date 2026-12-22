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

    ROWID_NAMES = {"rowid", "_rowid_", "oid"}

    # *list_of_changed* holds the positions the SET list assigns (-1: the rowid).
    def self.certain?(session : Session, table : WriteTable, statement : SQL::Update, override : ConflictAction,
                      list_of_changed : Array(Int32)) : Bool
      return true if StatementJournal.update_in_rowid_order?(session, table, statement, override, list_of_changed, nil)
      new(table, statement, list_of_changed, analyzed: !session.table("sqlite_stat1").nil?).scan_certain?
    end

    def initialize(@table : WriteTable, @statement : SQL::Update, @list_of_changed : Array(Int32), *, @analyzed : Bool = false)
      @table_name = @statement.table.alias_name.try(&.value) || @table.name
    end

    # Whether C's scan is known: every index it could read either is changed,
    # which makes the UPDATE write in rowid order, or is the only one left and
    # answers the WHERE.
    def scan_certain? : Bool
      return false if @statement.indexed_by
      return true if @statement.not_indexed && !@table.without_rowid?
      candidates = @table.list_of_indexes.select { |rule| !changed?(rule) && usable?(rule) }
      return candidates.empty? || primary_key_answers?(candidates) if @table.without_rowid?
      candidates.select! { |rule| searchable?(rule) }
      return true if candidates.empty?
      candidates.size == 1 && answers_where?(candidates[0])
    end

    # Whether the primary key of a WITHOUT ROWID table answers the WHERE and
    # none of *candidates* can. C reads the whole of a narrower index only
    # when it has nothing to search with (#369).
    private def primary_key_answers?(candidates : Array(IndexRule)) : Bool
      return false unless where = @statement.where
      return false if candidates.any? { |rule| searchable?(rule) }
      return false unless comparator = @table.layout.comparator
      in_key_order?(@table.layout.list_of_primary_key_positions[0], comparator.list_of_key_columns[0], where)
    end

    private def changed?(rule : IndexRule) : Bool
      rule.layout.list_of_key_positions.any? { |position| position >= 0 && @list_of_changed.includes?(position) }
    end

    # Whether C may read *rule*'s index at all: a partial one only when the
    # WHERE implies its condition (whereUsablePartialIndex), so it has to
    # name one of the condition's columns.
    private def usable?(rule : IndexRule) : Bool
      return true unless condition = rule.where
      where_names_column_of?(condition.to_sql)
    end

    # Whether the planner may search *rule*'s index: the WHERE names its first
    # column, or any column when ANALYZE ran (a skip-scan). C never scans a
    # whole index of a rowid table for an UPDATE (whereLoopAddBtree,
    # WHERE_ONEPASS_DESIRED), unless it is partial.
    private def searchable?(rule : IndexRule) : Bool
      return true if rule.where
      positions = rule.layout.list_of_key_positions
      first = positions[0]
      return where_names_column_of?(rule.list_of_key_expressions.map(&.to_sql).join(' ')) if first < 0
      return where_names?(first) unless @analyzed
      positions.any? { |position| position < 0 || where_names?(position) }
    end

    private def where_names?(position : Int32) : Bool
      return false unless where = @statement.where
      TextScan.contains_word?(where.to_sql, @table.list_of_columns[position].column_name)
    end

    # Whether the WHERE names a column that *text* names too.
    private def where_names_column_of?(text : String) : Bool
      @table.list_of_columns.each_index.any? { |position| TextScan.contains_word?(text, @table.list_of_columns[position].column_name) && where_names?(position) }
    end

    # Whether the WHERE compares *rule*'s first column, an ascending one, with
    # constants, and every other term leaves the choice of the index alone.
    private def answers_where?(rule : IndexRule) : Bool
      where = @statement.where
      return false unless where && rule.where.nil? && rule.list_of_key_expressions.empty?
      in_key_order?(rule.layout.list_of_key_positions[0], rule.layout.comparator.list_of_key_columns[0], where)
    end

    # Whether a search of *position*, compared as *key*, by *where* visits
    # the rows in ascending order.
    private def in_key_order?(position : Int32, key : KeyColumn, where : SQL::Expression) : Bool
      return false if key.descending || key.collation != @table.table_info.list_of_collations[position]
      compared, others = terms(where).partition { |term| compares_with_constants?(term, position) }
      !compared.empty? && others.none? { |term| names_key?(term, position) }
    end

    private def terms(where : SQL::Expression) : Array(SQL::Expression)
      return [where] of SQL::Expression unless where.is_a?(SQL::BinaryOperation) && where.operator.and?
      terms(where.left) + terms(where.right)
    end

    # Whether *term* names *position* or the rowid, which C could search too.
    private def names_key?(term : SQL::Expression, position : Int32) : Bool
      list = ROWID_NAMES.to_a
      {position, @table.rowid_alias}.each { |key| list << @table.list_of_columns[key].column_name if key }
      list.any? { |name| TextScan.contains_word?(term.to_sql, name) }
    end

    private def compares_with_constants?(where : SQL::Expression, position : Int32) : Bool
      case where
      when SQL::BinaryOperation
        return false unless RANGE_OPERATORS.includes?(where.operator)
        (column?(where.left, position) && constant?(where.right)) || (constant?(where.left) && column?(where.right, position))
      when SQL::Between
        !where.negated && column?(where.operand, position) && constant?(where.low) && constant?(where.high)
      else false
      end
    end

    # A value that reads no row and is not NULL as written.
    private def constant?(value : SQL::Expression) : Bool
      case value
      when SQL::Parameter then true
      when SQL::Literal   then value.kind.integer? || value.kind.float? || value.kind.string? || value.kind.blob?
      when SQL::UnaryOperation, SQL::BinaryOperation, SQL::FunctionCall
        ParameterScan::Walker.children(value).all? { |child| constant?(child) }
      else false
      end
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
