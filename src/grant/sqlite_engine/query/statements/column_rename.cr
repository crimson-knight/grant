module Grant::SQLiteEngine::Query
  class Session
    # Collects bindings only while resolving one stored view or trigger.
    property column_rename : ColumnRename? = nil
  end

  # Resolves names before editing a single CREATE statement. A reference
  # can bind to the old column, another column, or double-quoted text.
  # Only the first and last cases need edits (alter.c, renameFixQuotes).
  class ColumnRename
    @positions = Hash(String, UInt32).new.compare_by_identity
    @edits = {} of UInt32 => {UInt32, String}
    @trigger_on_source = false

    # Records the catalog being edited and the exact table being altered.
    def initialize(@session : Session, @catalog : Database, @source : TableInfo, @old : String, @target : SQL::Name)
    end

    # Returns the original bytes except at names resolved in this statement.
    def rewrite(sql : String) : String
      statement = SQL::Parser.parse_schema(sql, @positions)
      case statement
      when SQL::CreateTable
        table_definition(statement)
      when SQL::CreateIndex
        table = table_for(statement.table)
        statement.columns.each { |term| expression(term.expression, table) }
        statement.where.try { |condition| expression(condition, table) }
      when SQL::CreateView
        collect { Compiler.new(@session).compile(statement.query) }
      when SQL::CreateTrigger
        trigger_definition(statement)
      end
      return sql if @edits.empty?
      offset = 0_u32
      String.build do |output|
        @edits.keys.sort!.each do |start|
          finish, text = @edits[start]
          output << sql.byte_slice(offset, start - offset) << text
          offset = finish
        end
        output << sql.byte_slice(offset)
      end
    end

    # Keeps text a literal even when the new column acquires its spelling.
    def literal(column : SQL::Name) : Nil
      if start = @positions[column.text]?
        @edits[start] = {start + column.text.bytesize, "'#{column.value.gsub("'", "''")}'"}
      end
    end

    # Receives the table chosen by normal name resolution. Derived
    # columns of a view, subquery or CTE have no underlying table here.
    def bound(column : SQL::Name, table : TableInfo?) : Nil
      return unless table
      rename(column) if table.database.same?(@source.database) && SQL::Name.same?(table.name, @source.name)
    end

    # Renames OLD and NEW only for a trigger attached to the source.
    def trigger_column(column : SQL::Name) : Nil
      rename(column) if @trigger_on_source
    end

    private def rename(column : SQL::Name) : Nil
      return unless column.same?(@old)
      start = @positions[column.text]? || return
      plain = @target.text == @target.value && column.text == column.value && SchemaPlan.identifier(@target.value) == @target.value
      replacement = plain ? @target.value : SchemaAlteration.quoted(@target.value)
      @edits[start] = {start + column.text.bytesize, replacement}
    end

    private def collect(&) : Nil
      previous = @session.column_rename
      @session.column_rename = self
      yield
    ensure
      @session.column_rename = previous
    end

    private def table_for(name : SQL::Name) : TableInfo
      @session.table(name.value, @session.schema_name_of(@catalog)) || raise SQLError.new("no such table: #{name.value}")
    end

    private def expression(node : SQL::Expression, table : TableInfo) : Nil
      node.column_references.each do |reference|
        column = reference.column
        if table.list_of_column_names.any? { |candidate| column.same?(candidate) }
          bound(column, table)
        elsif !reference.table && column.text.starts_with?('"') && !RowidName.rowid?(table, column.value)
          literal(column)
        end
      end
    end

    private def foreign_key(clause : SQL::ForeignKeyClause) : Nil
      return unless @catalog.same?(@source.database) && clause.table.same?(@source.name)
      clause.columns.try(&.each { |column| rename(column) })
    end

    private def table_definition(statement : SQL::CreateTable) : Nil
      table = table_for(statement.name)
      statement.columns.each do |column|
        bound(column.name, table)
        column.constraints.each do |constraint|
          case constraint
          when SQL::CheckColumnConstraint, SQL::GeneratedConstraint
            expression(constraint.expression, table)
          when SQL::ReferencesConstraint
            foreign_key(constraint.clause)
          end
        end
      end
      statement.constraints.each do |constraint|
        case constraint
        when SQL::CheckTableConstraint
          expression(constraint.expression, table)
        when SQL::PrimaryKeyTableConstraint, SQL::UniqueTableConstraint
          constraint.columns.each { |term| key_expression(term.expression, table) }
        when SQL::ForeignKeyTableConstraint
          constraint.columns.each { |column| bound(column, table) }
          foreign_key(constraint.clause)
        end
      end
    end

    # TableParsing accepts a single-quoted key through one COLLATE.
    # Unlike a standalone index, its AST retains the literal node.
    private def key_expression(node : SQL::Expression, table : TableInfo) : Nil
      key = node.is_a?(SQL::Collate) ? node.operand : node
      if key.is_a?(SQL::Literal) && key.kind.string?
        bound(SQL::Name.new(SQL::Parser.dequote(key.text), key.text), table)
      else
        expression(node, table)
      end
    end

    private def trigger_definition(statement : SQL::CreateTrigger) : Nil
      trigger = TriggerDefinition.new(statement.name.value, statement.table.value, statement, @catalog)
      database = @session.table_database_of(trigger) || raise SQLError.new("no such table: #{trigger.table_name}")
      @trigger_on_source = database.same?(@source.database) && statement.table.same?(@source.name)
      statement.update_columns.try(&.each { |column| trigger_column(column) })
      statement.body.each { |step| write_targets(step) }
      target = if table = @session.table(trigger.table_name, @session.schema_name_of(database))
                 TriggerTarget.for_table(table)
               elsif view = @session.view(trigger.table_name)
                 ViewWritePlan.target_of(@session, view)
               else
                 raise SQLError.new("no such table: #{trigger.table_name}")
               end
      collect { TriggerProgram.new(trigger, target).compile(@session, ConflictAction::Default) }
    end

    # INSERT lists and SET destinations are names outside expressions.
    private def write_targets(step : SQL::Statement) : Nil
      return unless step.is_a?(SQL::Insert) || step.is_a?(SQL::Update)
      return unless step.table.name.same?(@source.name)
      schema = @session.schema_name_of(@catalog) unless @catalog.same?(@session.temp_database)
      return unless @session.table(step.table.name.value, schema).try(&.database.same?(@source.database))
      if step.is_a?(SQL::Insert)
        step.columns.try(&.each { |column| rename(column) })
        step.upserts.each { |upsert| upsert.assignments.try { |assignments| destinations(assignments) } }
      else
        destinations(step.assignments)
      end
    end

    private def destinations(assignments : Array(SQL::Assignment)) : Nil
      assignments.each { |assignment| assignment.columns.each { |column| rename(column) } }
    end
  end
end
