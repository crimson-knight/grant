module Grant::SQLiteEngine::Query
  # The checks PRAGMA integrity_check makes of each row of one table, in the
  # order of PragTyp_INTEGRITY_CHECK's row loop (pragma.c): a WITHOUT ROWID
  # table's key order, each column's NULL and type, the CHECK constraints, and
  # the row's entry in every index. PRAGMA quick_check (*quick*, isQuick)
  # leaves out the key order and the index entries.
  class IntegrityRowCheck
    # The faults found, with C's text.
    getter list_of_problems : Array(String)

    @list_of_cursors : Array(IndexCursor)
    @list_of_layouts : Array(IndexLayout)

    def initialize(@session : Session, @table : WriteTable, @quick : Bool, @list_of_problems : Array(String),
                   @maximum_problems : UInt32 = IntegrityCheck::MAXIMUM_PROBLEMS)
      @run = WriteRun.new(@session, [] of Value)
      @list_of_layouts = @table.list_of_index_layouts
      @list_of_cursors = @list_of_layouts.map do |index|
        IndexCursor.new(@table.database, index.entry.root_page, IndexOrder.of(index.comparator.list_of_key_columns, @table.database.text_encoding))
      end
      @list_of_counts = Array(UInt64).new(@list_of_layouts.size, 0_u64)
      # C counts the rows it reads (reg[7]) and names a row by that number.
      @row_number = 0_u64
      @previous_key = nil.as(Array(Value)?)
    end

    # Compiles the CHECK constraints. C does so for a table without a row
    # too, and words an unknown function its own way there.
    def compile : Nil
      @run.compile_checks(@table) unless @session.ignore_check_constraints?
    rescue error : SQLError
      name = error.message.try(&.lchop?("no such function: "))
      raise error unless name
      raise SQLError.new("unknown function: #{name}()")
    end

    # Checks every row, then the entry count of every index without a WHERE.
    # Ends early once the PRAGMA has all the faults it reports.
    def check : Nil
      @run.cursor_rows(@table) do |rowid, row|
        @row_number += 1
        check_key_order(row) unless @quick
        check_columns(row)
        @list_of_problems << "CHECK constraint failed in #{@table.name}" if @run.refused_by_a_check?(@table, row, rowid)
        @list_of_layouts.each_with_index do |index, offset|
          next unless @run.index_includes?(@table, index, row, rowid)
          @list_of_counts[offset] += 1
          check_entry(index, @list_of_cursors[offset], row, rowid) unless @quick
        end
        return if @list_of_problems.size >= @maximum_problems
      end
      @list_of_layouts.each_with_index do |index, offset|
        next if index.partial?
        entries = 0_u64
        @table.database.each_index_entry(index.entry) { entries += 1 }
        @list_of_problems << "wrong # of entries in index #{index.entry.object_name}" if entries != @list_of_counts[offset]
      end
    end

    # "Verify WITHOUT ROWID keys are in ascending order".
    private def check_key_order(row : Array(Value)) : Nil
      return unless comparator = @table.layout.comparator
      key = @table.layout.list_of_primary_key_positions.map { |position| row[position] }
      if (previous = @previous_key) && comparator.compare(key, previous, key.size) <= 0
        @list_of_problems << "row not in PRIMARY KEY order for #{@table.name}"
      end
      @previous_key = key
    end

    # "Verify datatypes for all columns".
    private def check_columns(row : Array(Value)) : Nil
      definition = @table.definition
      @table.list_of_columns.each do |rule|
        next if rule.position == @table.rowid_alias
        value = row[rule.position]
        if value.nil?
          @list_of_problems << "NULL value in #{column_text(rule)}" if rule.not_null
          next
        end
        column = definition.list_of_columns[rule.position]
        problem = definition.strict? ? strict_problem(column.declared_type.upcase, value) : affinity_problem(column.affinity, value)
        @list_of_problems << "#{problem} value in #{column_text(rule)}" if problem
      end
    end

    private def column_text(rule : ColumnRule) : String
      "#{@table.name}.#{rule.column_name}"
    end

    # A STRICT column other than ANY holds exactly its type (aStdTypeMask); a
    # REAL one can store a whole number as an INTEGER.
    private def strict_problem(declared_type : String, value : Value) : String?
      holds = case declared_type
              when "INT", "INTEGER" then value.is_a?(Int64)
              when "REAL"           then value.is_a?(Int64) || value.is_a?(Float64)
              when "TEXT"           then value.is_a?(String)
              when "BLOB"           then value.is_a?(Bytes)
              else                       true
              end
      "non-#{declared_type}" unless holds
    end

    # Without STRICT, a TEXT column holds no number, and a numeric one no
    # text that converts to a number.
    private def affinity_problem(affinity : Affinity, value : Value) : String?
      case affinity
      when .blob?
        nil
      when .text?
        "NUMERIC" if value.is_a?(Int64) || value.is_a?(Float64)
      else
        "TEXT" if value.is_a?(String) && !StoredValue.numeric(value).is_a?(String)
      end
    end

    # "Validate index entries for the current row": the first fault ends the
    # checks of this index.
    private def check_entry(index : IndexLayout, cursor : IndexCursor, row : Array(Value), rowid : Int64?) : Nil
      entry = @run.index_entry(@table, index, row, rowid)
      name = index.entry.object_name
      stored = cursor.seek(entry) ? cursor.record : nil
      if stored.nil? || index.comparator.compare(stored, entry, entry.size) != 0
        @list_of_problems << "row #{@row_number} missing from index #{name}"
      elsif rowid && stored.last? != rowid
        @list_of_problems << "rowid not at end-of-record for row #{@row_number} of index #{name}"
      elsif values_differ?(index, stored, entry)
        @list_of_problems << "row #{@row_number} values differ from index #{name}"
      elsif index.unique? && !null_key?(index, entry) && cursor.advance &&
            index.comparator.compare(cursor.record, entry, index.key_count) == 0
        @list_of_problems << "non-unique entry in index #{name}"
      end
    end

    # "Any indexed columns with non-BINARY collations must still hold the
    # exact same text value as the table."
    private def values_differ?(index : IndexLayout, stored : Array(Value), entry : Array(Value)) : Bool
      index.comparator.list_of_key_columns.each_with_index.any? do |column, offset|
        next false if offset >= index.key_count || column.collation.binary?
        ValueSemantics.compare(stored[offset], entry[offset], Collation::Binary) != 0
      end
    end

    # An entry with a NULL in its key is unique. C does not look at a NOT
    # NULL column, so two NULLs there are not unique.
    private def null_key?(index : IndexLayout, entry : Array(Value)) : Bool
      (0...index.key_count).any? do |offset|
        next false unless entry[offset].nil?
        position = index.list_of_key_positions[offset]
        position == IndexLayout::EXPRESSION || @table.list_of_columns[position].not_null.nil?
      end
    end
  end

  class WriteRun
    # Compiles the CHECK constraints of *table*, so that one that cannot
    # compile fails before any row is read.
    def compile_checks(table : WriteTable) : Nil
      check_programs(table)
    end

    # Whether a CHECK constraint of *table* is false for the stored *row*.
    # The last one declared is evaluated first, as in C, which decides
    # between a false one and one that raises an error.
    def refused_by_a_check?(table : WriteTable, row : Array(Value), rowid : Int64?) : Bool
      return false if table.list_of_checks.empty? || @session.ignore_check_constraints?
      check_programs(table).reverse_each do |program|
        pseudo = program.list_of_pseudo_tables[0]
        pseudo.row = row
        pseudo.rowid = rowid
        value = program.evaluate(@list_of_parameters).try(&.[0]?)
        return true if !value.nil? && ValueSemantics.truth(value, @session.database.text_encoding) == false
      end
      false
    end
  end
end
