module Grant::SQLiteEngine::Query
  # Where a stored statement names one table, or one column of it, as the
  # compiler resolves the names. RENAME edits the text at these places and
  # nowhere else, so an alias, a CTE or another table's column of the same
  # name stays (alter.c, renameColumnFunc and renameTableFunc).
  class NameUses
    # The places, as byte offsets in the statement's text.
    getter list_of_starts = Set(UInt32).new
    # Where a name in double quotes means no column, so stands for its text.
    # RENAME COLUMN and DROP COLUMN put it in single quotes, or a column that
    # gets this name later would take its place (alter.c, renameFixQuotes).
    getter list_of_text_starts = Set(UInt32).new
    # The FROM entries that go by the table's own name, by slot.
    @unaliased_slots = Set(Int32).new

    @column_name : String?

    # The uses of the table's name, or with *column* those of its column at
    # that position. *within*: the SQL whose names are meant, when the
    # compiler reads other statements beside it.
    def initialize(@table : TableInfo, @column : Int32? = nil, @within : String? = nil)
      @column_name = @column.try { |column| @table.list_of_column_names[column] }
    end

    # The CREATE TABLE *statement* of the table itself (*own*) or of another
    # one, which can only refer to it with REFERENCES. A text in single quotes
    # that is a key term is left to the caller.
    # collar: none, it has no bounds; alter_column_names_differential_spec.cr covers it through RENAME COLUMN
    def note_create_table(statement : SQL::CreateTable, own : Bool, compiler : Compiler) : Nil
      statement.columns.each do |column|
        note_own_column(column.name) if own
        column.constraints.each do |constraint|
          case constraint
          when SQL::ReferencesConstraint  then note_references(constraint.clause)
          when SQL::CheckColumnConstraint then note_expression(constraint.expression, compiler) if own
          when SQL::GeneratedConstraint   then note_expression(constraint.expression, compiler) if own
          end
        end
      end
      statement.constraints.each do |constraint|
        case constraint
        when SQL::ForeignKeyTableConstraint
          constraint.columns.each { |name| note_own_column(name) } if own
          note_references(constraint.clause)
        when SQL::CheckTableConstraint then note_expression(constraint.expression, compiler) if own
        when SQL::PrimaryKeyTableConstraint, SQL::UniqueTableConstraint
          constraint.columns.each { |term| note_expression(term.expression, compiler) } if own
        end
      end
    end

    # The CREATE INDEX *statement* of an index of the table.
    # collar: none, it has no bounds; alter_column_names_differential_spec.cr covers it through RENAME COLUMN
    def note_create_index(statement : SQL::CreateIndex, compiler : Compiler) : Nil
      statement.columns.each { |term| note_expression(term.expression, compiler) }
      statement.where.try { |where| note_expression(where, compiler) }
    end

    # collar: none, #note_create_table reaches it; name_uses_spec.cr covers it there
    private def note_references(clause : SQL::ForeignKeyClause) : Nil
      return unless clause.table.same?(@table.name)
      clause.columns.try(&.each { |name| note_own_column(name) })
    end

    # collar: none, #note_create_table reaches it; name_uses_spec.cr covers it there
    private def note_own_column(name : SQL::Name) : Nil
      column_name = @column_name
      note(name) if column_name && name.same?(column_name)
    end

    # The names of an expression over the table alone.
    # collar: none, #note_create_table reaches it; alter_column_names_differential_spec.cr covers it there
    private def note_expression(expression : SQL::Expression, compiler : Compiler) : Nil
      if expression.is_a?(SQL::ColumnReference)
        qualifier = expression.table
        if qualifier.nil? || qualifier.same?(@table.name)
          @column_name ? note_own_column(expression.column) : qualifier.try { |name| note(name) }
        end
        note_text(expression.column) if qualifier.nil? && names_no_column?(expression.column)
      end
      compiler.children_of(expression).each { |child| note_expression(child, compiler) }
    end

    # The FROM clause names *table* as *reference*.
    # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME TO
    def note_table(reference : SQL::TableReference, table : TableInfo, slot : Int32) : Nil
      return unless @column.nil? && same_table?(table)
      note(reference.name)
      @unaliased_slots << slot unless reference.alias_name
    end

    # *reference* resolved to a column (or the rowid) of *entry*; *index* is
    # the column's.
    # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME COLUMN
    def note_column(reference : SQL::ColumnReference, entry : FromEntry, index : Int32?) : Nil
      table = entry.table
      return unless table && same_table?(table)
      if column = @column
        note(reference.column) if index == column
      else
        note_qualifier(reference.table, entry)
      end
    end

    # The table's name before a dot.
    # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME TO
    def note_qualifier(name : SQL::Name?, entry : FromEntry) : Nil
      note(name) if name && @column.nil? && @unaliased_slots.includes?(entry.slot)
    end

    # *name* stands for its text.
    # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME COLUMN
    def note_text(name : SQL::Name) : Nil
      start = name.start
      return unless start && name.text.starts_with?('"')
      within = @within
      return if within && within.to_slice[start, name.text.bytesize]? != name.text.to_slice
      @list_of_text_starts << start
    end

    # collar: none, a yes or no without bounds; name_uses_spec.cr covers both through #note_text
    private def names_no_column?(name : SQL::Name) : Bool
      @table.column_index(name.value).nil? && !ExpressionCompiler::ROWID_NAMES.includes?(name.value.downcase)
    end

    private def note(name : SQL::Name) : Nil
      name.start.try { |start| @list_of_starts << start }
    end

    # collar: none, a yes or no without bounds; name_uses_spec.cr covers both through #note_column
    private def same_table?(table : TableInfo) : Bool
      @table.database.same?(table.database) && table.name.compare(@table.name, case_insensitive: true) == 0
    end
  end

  class Compiler
    # What notes the names of the statement being compiled: those of a view's
    # body, not of a view it reads.
    @name_uses : NameUses? = nil

    # Resolves *query*, the body of a view, and gives *uses* each name.
    # collar: none, it has no bounds; alter_view_names_differential_spec.cr covers it through RENAME
    def note_names(query : SQL::SelectStatement, uses : NameUses) : Nil
      @name_uses = uses
      @view_depth += 1
      compile_query(query, nil, nil)
    ensure
      @view_depth -= 1
      @name_uses = nil
    end

    # Who notes a name in double quotes that stands for its text: the view's
    # or the trigger's notes, or nil.
    # collar: none, the expression compiler reaches it; name_uses_spec.cr covers it through #note_names
    private def text_uses : NameUses?
      @view_depth == 0 ? @trigger_scope.try(&.name_uses) : name_uses
    end

    # The notes to keep here, or nil.
    # collar: none, the compiler reaches it; name_uses_spec.cr covers it through #note_names
    private def name_uses : NameUses?
      @view_depth == 1 ? @name_uses : nil
    end
  end
end
