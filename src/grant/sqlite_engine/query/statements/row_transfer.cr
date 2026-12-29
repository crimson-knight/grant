module Grant::SQLiteEngine::Query
  # An INSERT INTO a SELECT * FROM b that C runs by copying the records of
  # one b-tree to another, without reading a column (xferOptimization).
  # Grant writes such rows one by one; what matters here is which checks C
  # leaves out.
  module RowTransfer
    # Whether C copies the rows of *statement* whatever *table* holds. A
    # copy it can only make into an empty table comes with the code for each
    # row, which decides then. *override* is the statement's conflict policy;
    # the caller knows that no trigger, RETURNING or foreign key takes part.
    def self.copies?(session : Session, table : WriteTable, statement : SQL::Insert, override : ConflictAction) : Bool
      return false if statement.columns || statement.with_clause || !statement.upserts.empty?
      action = StatementJournal.resolved(override, table.rowid_alias ? table.rowid_conflict : nil)
      return false unless action.abort? || action.rollback?
      return false if table.without_rowid? || table.list_of_indexes.any?(&.unique?)
      return false if table.rowid_alias.nil? && !table.list_of_indexes.empty?
      reference = statement.source.try { |source| only_table(source) }
      return false unless reference
      name, schema = reference.name.value, reference.schema.try(&.value)
      # A view comes before a table of an attached database.
      return false if (schema.nil? || schema.compare("main", case_insensitive: true) == 0) && session.view(name)
      source = session.write_table(name, schema)
      !source.nil? && same_shape?(table, source)
    end

    # The table *statement* reads as a plain SELECT * FROM one table.
    private def self.only_table(statement : SQL::SelectStatement) : SQL::TableReference?
      core = statement.cores.first
      return unless core.is_a?(SQL::SelectClause) && statement.cores.size == 1
      return unless statement.with_clause.nil? && statement.order_by.empty? && statement.limit.nil?
      return unless core.where.nil? && core.group_by.empty? && !core.distinct.distinct?
      column = core.columns.first
      return unless core.columns.size == 1 && column.is_a?(SQL::AllColumns) && column.table.nil?
      list_of_items = core.from.try(&.items)
      return unless list_of_items && list_of_items.size == 1
      reference = list_of_items.first.source
      reference if reference.is_a?(SQL::TableReference) && reference.indexed_by.nil?
    end

    # Whether a record of *source* is a valid record of *table* as it is.
    private def self.same_shape?(table : WriteTable, source : WriteTable) : Bool
      return false if table.database.same?(source.database) && table.table_info.root_page == source.table_info.root_page
      return false if source.without_rowid? || table.rowid_alias != source.rowid_alias
      return false if table.definition.strict? && !source.definition.strict?
      return false unless table.list_of_columns.size == source.list_of_columns.size
      return false unless table.list_of_columns.each_index.all? { |position| same_column?(table, source, position) }
      return false unless table.list_of_indexes.all? { |rule| source.list_of_indexes.any? { |other| same_index?(table, rule, source, other) } }
      same_checks?(table, source)
    end

    private def self.same_column?(table : WriteTable, source : WriteTable, position : Int32) : Bool
      column, other = table.definition.list_of_columns[position], source.definition.list_of_columns[position]
      rule, other_rule = table.list_of_columns[position], source.list_of_columns[position]
      return false unless column.generated == other.generated && column.affinity == other.affinity
      return false unless column.collation.compare(other.collation, case_insensitive: true) == 0
      # An ANY column holds what a BLOB column of a STRICT table refuses.
      return false if table.definition.strict? && typed_blob?(column) && !typed_blob?(other)
      return false if rule.not_null && other_rule.not_null.nil?
      return false unless same_expression?(table, rule.generated_expression, source, other_rule.generated_expression)
      # A row can be older than its table's later columns, which then read
      # as their DEFAULT.
      position == 0 || column.generated != ColumnDefinition::Generated::None ||
        rule.default_expression.try(&.to_sql) == other_rule.default_expression.try(&.to_sql)
    end

    private def self.typed_blob?(column : ColumnDefinition) : Bool
      column.declared_type.compare("BLOB", case_insensitive: true) == 0
    end

    # xferCompatibleIndex.
    private def self.same_index?(table : WriteTable, rule : IndexRule, source : WriteTable, other : IndexRule) : Bool
      return false unless rule.conflict == other.conflict && rule.unique? == other.unique?
      layout, other_layout = rule.layout, other.layout
      return false unless layout.list_of_key_positions == other_layout.list_of_key_positions
      return false unless layout.comparator.list_of_key_columns == other_layout.comparator.list_of_key_columns
      return false unless same_expression?(table, rule.where, source, other.where)
      rule.list_of_key_expressions.zip(other.list_of_key_expressions).all? { |key, other_key| same_expression?(table, key, source, other_key) }
    end

    # xferCompatibleCheck. A CHECK that reads the rowid would see another
    # one in a table that numbers its own rows.
    private def self.same_checks?(table : WriteTable, source : WriteTable) : Bool
      return true if table.list_of_checks.empty?
      return false unless table.list_of_checks.size == source.list_of_checks.size
      table.list_of_checks.zip(source.list_of_checks).all? do |check, other|
        same_expression?(table, check.expression, source, other.expression) &&
          (!table.rowid_alias.nil? || list_of_words(table, check.expression).none? { |place, _| place == ROWID })
      end
    end

    # sqlite3ExprCompare of two expressions, each over its own table: they
    # read the same columns, by position, and do the same with them.
    private def self.same_expression?(table : WriteTable, value : SQL::Expression?, source : WriteTable, other : SQL::Expression?) : Bool
      return value.nil? && other.nil? unless value && other
      list_of_words(table, value) == list_of_words(source, other)
    end

    # What a word that names the rowid, and one that names no column, has
    # for its place.
    private ROWID     = -1
    private NO_COLUMN = -2

    # The words of *value*: a column by its place in *table*, a string or
    # number as written, any other word in lower case. The table's own name
    # before a column is left out.
    private def self.list_of_words(table : WriteTable, value : SQL::Expression) : Array({Int32, String})
      list_of_tokens = SchemaTokenizer.tokenize(value.to_sql)
      list = [] of {Int32, String}
      list_of_tokens.each_with_index do |token, index|
        following = list_of_tokens[index + 1]?
        next if token.punctuation?('.') || (token.name? && following.try(&.punctuation?('.')))
        list << if !token.kind.word? && !token.kind.identifier?
          {NO_COLUMN, token.text}
        elsif following.try(&.punctuation?('('))
          {NO_COLUMN, token.text.downcase}
        elsif position = table.table_info.column_index(token.text)
          {position == table.rowid_alias ? ROWID : position, ""}
        elsif RowidName.rowid?(table.table_info, token.text)
          {ROWID, ""}
        else
          {NO_COLUMN, token.text.downcase}
        end
      end
      list
    end
  end
end
