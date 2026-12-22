module Grant::SQLiteEngine
  # How the writer builds and orders the entries of one index of a table
  # (fileformat2.html §2.5, sqlite3CreateIndex): the table columns of its key
  # terms, the columns appended after them (the rowid, or the primary key
  # columns of a WITHOUT ROWID table that the key does not already hold
  # with the same collation), each column's collation and order, and
  # whether two rows may share a key.
  #
  # A key term that is an expression (C's XN_EXPR) has the position
  # `EXPRESSION`; its value comes from evaluating SQL, which the query
  # layer does (`Query::WriteRun#index_entry`) and passes to `entry_for`.
  class IndexLayout
    # The key position of an expression term (XN_EXPR).
    EXPRESSION = -2

    getter entry : SchemaEntry
    getter list_of_key_positions : Array(Int32)
    getter list_of_tail_positions : Array(Int32)
    getter comparator : KeyComparator
    getter? unique : Bool
    getter? primary_key : Bool
    # A WHERE clause: rows it rejects have no entry.
    getter? partial : Bool
    # The table columns the expression terms mention.
    getter list_of_expression_columns : Array(Int32)

    # The error when the index has no entry for a row of *table_name*. In an
    # index of an earlier Grant release another program's work is the likely
    # cause, and REINDEX the remedy.
    # collar: none, one of two errors; index_readings_spec.cr covers both through DELETE
    def missing_entry(table_name : String) : Error
      return Error.new(MixedIndexEntries.new(@entry).message) unless @reading.current?
      CorruptDatabase.new("index #{@entry.object_name} has no entry for a row of #{table_name}", @entry.root_page)
    end

    # How the entries are read: the key terms above follow it.
    getter reading : IndexReading
    # The word an earlier release put in every entry for a term in single
    # quotes, by key term (nil for the others).
    getter list_of_words : Array(String?)

    def initialize(@entry : SchemaEntry, @list_of_key_positions : Array(Int32), @list_of_tail_positions : Array(Int32),
                   @comparator : KeyComparator, @unique : Bool, @primary_key : Bool, @partial : Bool = false,
                   @list_of_expression_columns : Array(Int32) = [] of Int32,
                   @reading : IndexReading = IndexReading::Current, @list_of_words : Array(String?) = [] of String?)
    end

    # Whether some key term is an expression.
    def has_expressions? : Bool
      @list_of_key_positions.includes?(EXPRESSION)
    end

    # Whether writing a row needs SQL evaluated: a WHERE or an expression.
    def needs_evaluation? : Bool
      @partial || has_expressions?
    end

    # Whether changing the columns at *positions* can change the entry of
    # a row: a key column, or a column an expression term mentions.
    def depends_on_any?(positions : Array(Int32)) : Bool
      @list_of_key_positions.any? { |position| positions.includes?(position) } ||
        @list_of_expression_columns.any? { |position| positions.includes?(position) }
    end

    # Number of key terms; two entries with equal key terms conflict in a
    # UNIQUE index unless one of them holds a NULL.
    def key_count : Int32
      @list_of_key_positions.size
    end

    # Whether two entries hold the same key, which a UNIQUE index refuses;
    # NULLs are distinct.
    # collar: none, a yes or no without bounds; entry_sorter_spec.cr covers it
    def same_index_key?(left : Array(Value), right : Array(Value)) : Bool
      @comparator.compare(left, right, key_count) == 0 && (0...key_count).none? { |position| left[position].nil? }
    end

    # The entry for a row: *values* are the row's columns in declared order
    # (the rowid alias holding the rowid) and *rowid* is nil for a WITHOUT
    # ROWID table.
    #
    # *expression_values* hold the values of the expression terms in key
    # order; an index with expression terms needs them.
    def entry_for(values : Array(Value), rowid : Int64?, expression_values : Array(Value)? = nil) : Array(Value)
      fill_entry(Array(Value).new(@list_of_key_positions.size + @list_of_tail_positions.size + 1), values, rowid, expression_values)
    end

    # `entry_for`, written into *key* (emptied first) instead of a new array.
    # collar: none, it copies the key values in order; index_readings_spec.cr covers it through writes under each reading
    def fill_entry(key : Array(Value), values : Array(Value), rowid : Int64?, expression_values : Array(Value)? = nil) : Array(Value)
      raise MixedIndexEntries.new(@entry) if @reading.mixed?
      key.clear
      next_expression = 0
      @list_of_key_positions.each do |position|
        if position == EXPRESSION
          computed = expression_values || raise Error.new("index #{@entry.object_name} has expression terms; their values are needed")
          key << computed[next_expression]
          next_expression += 1
        else
          key << values[position]
        end
      end
      @list_of_tail_positions.each { |position| key << values[position] }
      key << rowid if rowid
      key
    end

    # The key columns of the primary key of a WITHOUT ROWID table: position,
    # collation and order of each.
    def self.primary_key_columns(table : TableDefinition) : Array({Int32, KeyColumn})
      terms = primary_key_terms(table)
      table.primary_key_positions.map do |position|
        column_name = table.list_of_primary_key_columns[position]
        index = table.column_index(column_name) || raise SchemaError.new("primary key names missing column #{column_name}")
        descending = terms.try { |list| list[position]?.try(&.descending) } || false
        {index, KeyColumn.new(Collation.named(table.primary_key_collation(position)), descending)}
      end
    end

    private def self.primary_key_terms(table : TableDefinition) : Array(IndexDefinition::KeyTerm)?
      wanted = table.list_of_primary_key_columns.map(&.downcase)
      position = table.list_of_unique_constraints.index { |columns| columns.map(&.downcase) == wanted }
      position ? table.list_of_unique_constraint_terms[position]? : nil
    end

    # The layout of the index *entry* of *table*, its key terms read as
    # *reading* tells.
    # collar: none, the engine builds one per index of a table it uses; the query specs cover it there
    def self.build(entry : SchemaEntry, table : TableDefinition, encoding : TextEncoding,
                   reading : IndexReading = IndexReading::Current) : IndexLayout
      terms, unique, partial = key_terms(entry, table, reading)
      positions = [] of Int32
      columns = [] of KeyColumn
      mentioned = [] of Int32
      terms.each do |term|
        column_name = term.column_name
        index = column_name ? table.column_index(column_name) : nil
        unless index
          # An expression, or a double-quoted name that is no column (a
          # string under DQS): its collation is the one written for it.
          positions << EXPRESSION
          columns << KeyColumn.new(Collation.named(term.collation || "BINARY"), term.descending)
          names = term.list_of_mentioned_names
          names += [term.word] if term.word
          names.each do |name|
            next unless name
            if found = table.column_index(name)
              mentioned << found unless mentioned.includes?(found)
            end
          end
          next
        end
        collation = term.collation || table.list_of_columns[index].collation
        positions << index
        columns << KeyColumn.new(Collation.named(collation), term.descending)
      end
      tail = [] of Int32
      if table.without_rowid?
        primary_key_columns(table).each do |position, key_column|
          held = positions.each_with_index.any? { |held_position, term_index| held_position == position && columns[term_index].collation == key_column.collation }
          next if held
          tail << position
          # The automatic index of a UNIQUE constraint gets the key columns
          # in ascending order whatever the key declares (build.c,
          # convertToWithoutRowidTable, "bAscKeyBug", ticket bba7b69f9849b5bf);
          # CREATE INDEX copies the declared order.
          columns << (entry.sql.nil? ? KeyColumn.new(key_column.collation, false) : key_column)
        end
      end
      primary = entry.sql.nil? && same_columns?(terms, table.list_of_primary_key_columns)
      new(entry, positions, tail, KeyComparator.new(columns, encoding), unique, primary, partial, mentioned, reading, terms.map(&.word))
    end

    private def self.same_columns?(terms : Array(IndexDefinition::KeyTerm), names : Array(String)) : Bool
      terms.size == names.size && terms.zip(names).all? { |term, name| term.column_name.try(&.downcase) == name.downcase }
    end

    # collar: none, .build reaches it; index_readings_spec.cr covers it there
    private def self.key_terms(entry : SchemaEntry, table : TableDefinition, reading : IndexReading) : {Array(IndexDefinition::KeyTerm), Bool, Bool}
      if sql = entry.sql
        definition = IndexDefinition.parse(sql, reading)
        return {definition.list_of_key_terms, definition.unique?, definition.partial?}
      end
      number = entry.object_name.rpartition('_').last.to_i?
      terms = number && number > 0 ? table.list_of_unique_constraint_terms[number - 1]? : nil
      raise CorruptDatabase.new("automatic index #{entry.object_name} matches no constraint of #{table.table_name}", 1_u32) unless terms
      {terms, true, false}
    end
  end
end
