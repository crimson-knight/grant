module Grant::SQLiteEngine::Query
  # The values `x IN (SELECT column FROM table)` compares with, read from the
  # table or one of its indexes at every test, as they are then. C does so
  # when an index holds the column's values in the order the comparison needs
  # (sqlite3FindInIndex), and a write that changes the table between two tests
  # changes their answers.
  abstract class LiveKeyLookup
    # Whether there is a row at all.
    abstract def empty? : Bool

    # Whether the smallest value is NULL, which it is when any value is.
    abstract def holds_null? : Bool

    # Whether *value*, already converted by `convert`, is one of the values.
    abstract def includes?(value : Value) : Bool

    # *value* as the comparison sees it.
    abstract def convert(value : Value) : Value
  end

  # `x IN (SELECT rowid FROM table)`: the rows of the table itself
  # (IN_INDEX_ROWID).
  class RowidLookup < LiveKeyLookup
    def initialize(table : TableInfo)
      @cursor = TableCursor.new(table.database, table.root_page)
    end

    def empty? : Bool
      !@cursor.first
    end

    def holds_null? : Bool
      false
    end

    def includes?(value : Value) : Bool
      value.is_a?(Int64) && @cursor.seek(value) && @cursor.rowid == value
    end

    # Any number equal to an integer names a row, and so does its text: 2.0
    # and '2' find the row 2 (OP_SeekRowid).
    def convert(value : Value) : Value
      number = ValueSemantics.apply_affinity(value, ExpressionAffinity::Numeric)
      return number unless number.is_a?(Float64) && REAL_KEYS.includes?(number)
      integer = number.to_i64
      integer.to_f64 == number ? integer : number
    end

    # The reals OP_SeekRowid converts to a rowid.
    REAL_KEYS = -9223372036854775808.0..9223372036854774784.0
  end

  # `x IN (SELECT column FROM table)` through an index whose first column is
  # *column* (IN_INDEX_INDEX_ASC, IN_INDEX_INDEX_DESC).
  class IndexKeyLookup < LiveKeyLookup
    def initialize(database : Database, root_page : UInt32, @order : IndexOrder, @affinity : ExpressionAffinity)
      @cursor = IndexCursor.new(database, root_page, @order)
    end

    def empty? : Bool
      !@cursor.first
    end

    # SQLite 3.51 tests the first physical entry even on a descending index.
    def holds_null? : Bool
      @cursor.first && @cursor.record[0]?.nil?
    end

    def includes?(value : Value) : Bool
      probe = [value]
      # A write since the last test may have changed the page the cursor is on.
      @cursor.forget_position
      @cursor.seek(probe) && @order.compare(@cursor.record, probe) == 0
    end

    def convert(value : Value) : Value
      ValueSemantics.apply_record_affinity(value, @affinity)
    end
  end

  class Compiler
    # Whether `x IN (SELECT column FROM table)` looks its values up live
    # (`LiveKeyLookup`). Set for the expressions of a write that are computed
    # while it changes tables; nothing changes during a SELECT, which
    # collects the values once.
    property? looks_keys_up_live = false

    # What C reads the values of *query*, compiled as *plan*, from when they
    # are tested against *operand* with *affinity* and *collation*; nil when
    # it collects them in a table of its own.
    # collar: none, compile_in_select calls it; live_key_lookup_spec.cr covers it through UPDATE
    private def live_keys_of(query : SQL::SelectStatement, plan : QueryPlan, affinity : ExpressionAffinity,
                             collation : Collation, context : QueryContext) : LiveKeyLookup?
      return unless looks_keys_up_live? && plan.outer_slots.empty? && plan.list_of_column_names.size == 1
      table = table_read_whole_by(query, context)
      return unless table
      column = plan.list_of_first_core_columns[0]?
      return RowidLookup.new(table) if column.is_a?(RowidExpr)
      return unless column.is_a?(ColumnExpr)
      position = column.column
      return if affinity >= ExpressionAffinity::Numeric && !table.list_of_affinities[position].numeric?
      # The newest index comes first in C's list.
      table.list_of_indexes.reverse_each do |layout|
        key = layout.comparator.list_of_key_columns.first?
        next if layout.needs_evaluation? || layout.list_of_key_positions.first? != position
        next unless key && key.collation == collation
        list_of_key_columns = layout.comparator.list_of_key_columns
        order = IndexOrder.new(list_of_key_columns.map(&.collation), list_of_key_columns.map(&.descending))
        return IndexKeyLookup.new(table.database, layout.entry.root_page, order, affinity)
      end
      # The PRIMARY KEY of a WITHOUT ROWID table is its oldest index.
      return unless table.without_rowid?
      name = table.definition.list_of_primary_key_columns.first?
      return unless name && table.column_index(name) == position && table.primary_key_order.collations[0]? == collation
      IndexKeyLookup.new(table.database, table.root_page, table.primary_key_order, affinity)
    end

    # The one table *query* reads as it is, without a WHERE or anything else
    # that picks among its rows (isCandidateForInOpt); nil for any other
    # query. DISTINCT needs its own set on SQLite 3.51.
    # collar: none, only #live_keys_of calls it; live_key_lookup_spec.cr covers it through UPDATE
    private def table_read_whole_by(query : SQL::SelectStatement, context : QueryContext) : TableInfo?
      return unless query.cores.size == 1 && query.limit.nil?
      core = query.cores[0]
      return unless core.is_a?(SQL::SelectClause) && !core.distinct.distinct? && core.where.nil? && core.having.nil? && core.group_by.empty?
      from = core.from
      return unless from && from.items.size == 1
      reference = from.items[0].source
      return unless reference.is_a?(SQL::TableReference)
      name = reference.name.value
      schema = reference.schema.try(&.value)
      if schema.nil?
        return if context.ctes.try(&.find(name))
        return if query.with_clause.try(&.tables.any?(&.name.value.compare(name, case_insensitive: true).zero?))
        pseudo = @pseudo_tables.try(&.[name.downcase]?)
        return if pseudo && !pseudo.outermost_only?
      end
      table = @session.table(name, schema)
      # A table of the temp schema hides a view of the same name in main.
      return if table.nil? || (@session.view(name) && (schema.nil? || schema.compare("main", case_insensitive: true) == 0))
      table.check_readable
      table
    end
  end
end
