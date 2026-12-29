module Grant::SQLiteEngine::Query
  class Session
    # Collects bindings only while resolving one stored view or trigger.
    property column_rename : ColumnRename? = nil
  end

  # Resolves names before editing a single CREATE statement. A reference
  # can bind to the old column, another column, or double-quoted text.
  # Only the first and last cases need edits (alter.c, renameFixQuotes).
  #
  # Name resolution reports each name it settles with what the name means.
  # Two things follow from the reports. A name that spells the old column
  # and has none was never looked at: `rewrite` refuses the statement instead
  # of leaving it half renamed. And the edited statement, resolved again after
  # the rename, has to give the same meanings in the same order (`verify`).
  class ColumnRename
    enum Kind
      # A column of a FROM entry.
      Source
      # A column of the row before or after a trigger's event.
      New
      Old
      # A column of the table a definition, an index or a destination is of.
      Table
      # A column named after REFERENCES.
      Parent
      # One of the two columns a USING or NATURAL join compares.
      Joined
      # A result column, by its alias.
      Alias
      # TRUE or FALSE.
      Constant
      # A double-quoted text.
      Text
    end

    # What a name means: a kind, the FROM entry or level it was found in, and
    # the column's position there (nil: a rowid that is no column). A view can
    # have more columns than fit a UInt16.
    record Meaning, kind : Kind, place : UInt32, column : UInt32?

    # One settled name, by where it starts (nil: a NATURAL join's column, which
    # is not written), and the text to put there (nil: it stays).
    record Report, start : UInt32?, size : UInt32, meaning : Meaning, replacement : String?

    @positions = Hash(String, UInt32).new.compare_by_identity
    @reports = [] of Report
    @list_of_meanings = [] of Meaning
    # The USING and NATURAL joins the resolver has read, by their place in the
    # statement: whether they compare the renamed column.
    @joins = Hash(SQL::FromItem, Bool).new.compare_by_identity
    @edited = ""
    @old : String
    @trigger_on_source = false

    # Records the catalog being edited, the exact table being altered, the
    # *position* of its renamed column, and what messages call the statement
    # ("trigger copies").
    def initialize(@session : Session, @catalog : Database, @source : TableInfo, @position : UInt32, @target : SQL::Name, @label : String)
      @old = @source.list_of_column_names[@position]
    end

    # Returns the original bytes except at names resolved in this statement.
    # Raises C's error when a join compares the renamed column, and
    # UnsupportedSQL, naming the statement, when one of its names spells the old
    # column and nothing settled what it means.
    def rewrite(sql : String) : String
      statement = labeled("") { resolve(sql) }
      refuse_join_key(statement) if statement
      labeled("") do
        refuse_unsettled_name(statement) if statement
        @list_of_meanings = @reports.map(&.meaning).reject(&.kind.text?)
        @edited = with_replacements(sql)
      end
    end

    # Resolves the rewritten statement against *source*, the table after the
    # rename. Raises C's "after rename" error when a name is lost, and
    # UnsupportedSQL when one now means something else.
    def verify(source : TableInfo) : Nil
      @source = source
      labeled(" after rename") { resolve(@edited) }
      return if @reports.map(&.meaning) == @list_of_meanings
      raise UnsupportedSQL.new("RENAME COLUMN #{@old} TO #{@target.value}, which changes what a name means in #{@label}")
    end

    private def labeled(moment : String, & : -> T) : T forall T
      yield
    rescue error : SQLError
      raise SQLError.new("error in #{@label}#{moment}: #{error.message}", error.result_code, error.extended_result_code)
    rescue error : UnsupportedSQL
      raise UnsupportedSQL.new("#{error.construct} in #{@label}")
    end

    # Keeps text a literal even when the new column acquires its spelling.
    def literal(column : SQL::Name) : Nil
      report(column, Meaning.new(:text, 0, nil), "'#{column.value.gsub("'", "''")}'")
    end

    # Receives the FROM entry chosen by normal name resolution and the
    # column's position, nil for the rowid. A column of a view, a subquery or
    # a CTE has no table here. While a TEMP table has the renamed table's name,
    # a statement of another schema that reads the name is refused. A `rowid`
    # that means the renamed column stays, as in C.
    def bound(column : SQL::Name, entry : FromEntry, position : UInt32?) : Nil
      table = entry.table
      if table && SQL::Name.same?(table.name, @source.name) && !table.database.same?(@catalog) && !@catalog.same?(@session.temp_database)
        raise UnsupportedSQL.new("RENAME COLUMN #{@old}, while #{@session.schema_name_of(table.database)}.#{table.name} has the table's name,")
      end
      own = !table.nil? && source?(table) && position == @position
      position ||= rowid_alias_of(table) if table
      report(column, Meaning.new(:source, entry.slot.to_u32, position), own ? replacement(column) : nil)
    end

    # Renames OLD and NEW only for a trigger attached to the source.
    # *position* is nil for the rowid and for the INTEGER PRIMARY KEY that is
    # it; the written name tells the two apart.
    def trigger_column(column : SQL::Name, kind : Kind, position : UInt32?) : Nil
      same_column = position ? position == @position : column.same?(@old)
      own = @trigger_on_source && same_column
      report(column, Meaning.new(kind, 0, position), own ? replacement(column) : nil)
    end

    # A name that is the alias of the result column at *position*.
    def aliased(column : SQL::Name, position : UInt32) : Nil
      report(column, Meaning.new(:alias, 0, position), nil)
    end

    # An unquoted name that is no column but TRUE or FALSE.
    def constant(column : SQL::Name) : Nil
      report(column, Meaning.new(:constant, 0, nil), nil)
    end

    # The resolver reads the USING or NATURAL join of *item*, which may compare
    # no column at all.
    def reads_join(item : SQL::FromItem) : Nil
      @joins[item] ||= false
    end

    # The columns the join of *item* compares: the right table's and the first
    # one on its left. *column* is the name after USING, which C leaves as it is,
    # and nil for a NATURAL join.
    def joined(item : SQL::FromItem, column : SQL::Name?, left : FromEntry, left_position : UInt32, right : FromEntry, right_position : UInt32) : Nil
      @joins[item] ||= renamed_column?(left, left_position) || renamed_column?(right, right_position)
      start = column.try { |name| @positions[name.text]? }
      return if column && start.nil?
      [{left, left_position}, {right, right_position}].each do |(entry, position)|
        @reports << Report.new(start, 0_u32, Meaning.new(:joined, entry.slot.to_u32, position), nil)
      end
    end

    # *term* is written as the result expression *result* is, so its names mean
    # what the names there mean (a compound's ORDER BY).
    def repeated(term : SQL::Expression, result : SQL::Expression) : Nil
      term.column_references.zip(result.column_references) do |repeat, first|
        start = @positions[first.column.text]? || next
        settled = @reports.reverse_each.find { |report| report.start == start } || next
        report(repeat.column, settled.meaning, settled.replacement)
      end
    end

    # How many names are settled so far, to come back to with `forget_after`.
    def number_of_reports : UInt32
      @reports.size.to_u32
    end

    # Takes back every report after the first *number*: a compound's ORDER BY
    # tries a name on each SELECT, and only the one that has it counts.
    def forget_after(number : UInt32) : Nil
      @reports.truncate(0, number.to_i32)
    end

    private def report(column : SQL::Name, meaning : Meaning, replacement : String?) : Nil
      start = @positions[column.text]? || return
      @reports << Report.new(start, column.text.bytesize.to_u32, meaning, replacement)
    end

    private def renamed_column?(entry : FromEntry, position : UInt32) : Bool
      table = entry.table
      !table.nil? && source?(table) && position == @position
    end

    private def source?(table : TableInfo) : Bool
      table.database.same?(@source.database) && SQL::Name.same?(table.name, @source.name)
    end

    private def position_in(list_of_column_names : Array(String), column : SQL::Name) : UInt32?
      list_of_column_names.index { |name| column.same?(name) }.try(&.to_u32)
    end

    private def rowid_alias_of(table : TableInfo) : UInt32?
      table.rowid_alias.try(&.to_u32)
    end

    # Plain where both the old name here and the new name in the ALTER are
    # written plain (renameEditSql, bQuote).
    private def replacement(column : SQL::Name) : String
      plain = @target.text == @target.value && column.text == column.value
      plain ? @target.value : SchemaAlteration.quoted(@target.value)
    end

    private def with_replacements(sql : String) : String
      edits = {} of UInt32 => Report
      @reports.each do |report|
        start = report.start || next
        if (earlier = edits[start]?) && earlier.replacement != report.replacement
          raise UnsupportedSQL.new("RENAME COLUMN #{@old}, a name with two meanings")
        end
        edits[start] = report
      end
      offset = 0_u32
      String.build do |output|
        edits.keys.sort!.each do |start|
          replacement = edits[start].replacement || next
          output << sql.byte_slice(offset, start - offset) << replacement
          offset = start + edits[start].size
        end
        output << sql.byte_slice(offset)
      end
    end

    # C refuses a join that compares the renamed column, wherever a view or a
    # trigger writes a SELECT: it names the last such join that its walk meets
    # (renameColumnJoinCheck). A join inside another view is that view's own.
    private def refuse_join_key(statement : SQL::Statement) : Nil
      return unless statement.is_a?(SQL::CreateView) || statement.is_a?(SQL::CreateTrigger)
      list_of_joins = [] of SQL::FromItem
      add_joins(statement, list_of_joins)
      if last_join = list_of_joins.reverse_each.find { |join| @joins[join]? }
        reason = natural?(last_join) ? "participates in a NATURAL JOIN" : "appears in a USING clause"
        place = statement.is_a?(SQL::CreateTrigger) ? "within TRIGGER" : (natural?(last_join) ? "in VIEW" : "of VIEW")
        raise SQLError.new("cannot rename #{@old} because it #{reason} #{place} #{statement.name.value}")
      end
      return if list_of_joins.all? { |join| !natural?(join) || @joins.has_key?(join) }
      raise UnsupportedSQL.new("RENAME COLUMN #{@old}, with a NATURAL join that Grant's engine does not resolve, in #{@label}")
    end

    private def natural?(joined : SQL::FromItem) : Bool
      joined.join.try(&.keywords.includes?("NATURAL")) || false
    end

    # Adds the joins of every SELECT in *node*, in the order C's walk meets
    # them, and the first of each FROM that compares the column before the others.
    private def add_joins(node : SQL::Node, found : Array(SQL::FromItem)) : Nil
      case node
      when SQL::SelectStatement
        node.cores.each_index do |index|
          add_joins_of_select(node, node.cores[-1 - index], index == 0, found)
        end
      when SQL::Update
        add_joins_of_parts([node.where] + node.assignments.map(&.value), found)
        add_joins_of_sources(node.from, found)
      when SQL::Upsert
        add_joins_of_parts((node.target || [] of SQL::OrderingTerm) + (node.assignments || [] of SQL::Assignment) + [node.where, node.target_where], found)
      else
        node.child_nodes.each { |child| add_joins(child, found) }
      end
    end

    # A compound's WITH, ORDER BY and LIMIT belong to its last SELECT.
    private def add_joins_of_select(query : SQL::SelectStatement, core : SQL::SelectCore, last : Bool, found : Array(SQL::FromItem)) : Nil
      select_clause = core.as?(SQL::SelectClause)
      from = select_clause.try(&.from)
      if list_of_joined = from.try(&.items)
        found.concat(list_of_joined.reverse)
      end
      add_joins_of_parts([query.with_clause], found) if last
      if select_clause
        add_joins_of_parts(select_clause.columns + [select_clause.where] + (list_of_joined || [] of SQL::FromItem).map(&.on) + select_clause.group_by + [select_clause.having], found)
      else
        add_joins(core, found)
      end
      add_joins_of_parts(query.order_by + [query.limit], found) if last
      add_joins_of_sources(from, found)
    end

    private def add_joins_of_parts(list_of_parts : Array, found : Array(SQL::FromItem)) : Nil
      list_of_parts.each { |part| add_joins(part, found) if part }
    end

    private def add_joins_of_sources(from : SQL::From?, found : Array(SQL::FromItem)) : Nil
      from.try(&.items.each { |joined| add_joins(joined.source, found) })
    end

    # The names of *statement* that spell the old column are each reported or
    # of a kind that is never a table's column.
    private def refuse_unsettled_name(statement : SQL::Statement) : Nil
      settled = Set(UInt32).new
      @reports.each { |report| report.start.try { |start| settled << start } }
      waiting = [statement] of SQL::Node
      while node = waiting.pop?
        names_of_other_things(node).each { |text| @positions[text]?.try { |start| settled << start } }
        waiting.concat(node.child_nodes) unless key_constraint?(node)
      end
      @positions.each do |text, start|
        next if settled.includes?(start) || !SQL::Name.same?(SQL::Parser.dequote(text), @old)
        raise UnsupportedSQL.new("RENAME COLUMN #{@old}, named at byte #{start} where Grant's engine does not resolve it,")
      end
    end

    private def key_constraint?(node : SQL::Node) : Bool
      node.is_a?(SQL::PrimaryKeyTableConstraint) || node.is_a?(SQL::UniqueTableConstraint)
    end

    # The texts in *node* itself that name something else than a table's
    # column: a table, an alias, a function, a collation, a string. What can
    # name a table's column is left out on purpose, so it has to be reported:
    # the column of a reference, the lists of INSERT, SET, USING, UPDATE OF
    # and of a key, and a string that is a whole key.
    private def names_of_other_things(node : SQL::Node) : Array(String)
      names = case node
              when SQL::ColumnReference                       then [node.schema, node.table]
              when SQL::FunctionCall                          then [node.name, node.over_name]
              when SQL::Collate, SQL::CollateConstraint       then [node.collation]
              when SQL::InTable                               then [node.schema, node.table]
              when SQL::ExpressionColumn                      then [node.alias_name]
              when SQL::AllColumns                            then [node.table]
              when SQL::CommonTableExpression                 then [node.name] + (node.columns || [] of SQL::Name)
              when SQL::TableReference                        then [node.schema, node.name, node.alias_name, node.indexed_by]
              when SQL::TableFunction, SQL::QualifiedTable    then [node.schema, node.name, node.alias_name]
              when SQL::SubquerySource, SQL::NestedJoin       then [node.alias_name]
              when SQL::Update, SQL::Delete                   then [node.indexed_by]
              when SQL::Window                                then [node.base]
              when SQL::WindowDefinition, SQL::ConstraintName then [node.name]
              when SQL::TableConstraintName                   then [node.name]
              when SQL::TypeName                              then node.words
              when SQL::ForeignKeyClause                      then [node.table] + node.match_names
              when SQL::GeneratedConstraint                   then [node.storage]
              when SQL::TableOption                           then [node.text]
              when SQL::DefaultConstraint                     then node.value.column_references.map(&.column)
              when SQL::CreateTable                           then [node.temporary, node.schema, node.name]
              when SQL::CreateIndex                           then [node.schema, node.name, node.table]
              when SQL::CreateView                            then [node.temporary, node.schema, node.name] + (node.columns || [] of SQL::Name)
              when SQL::CreateTrigger                         then [node.temporary, node.schema, node.name, node.table_schema, node.table]
              when SQL::Literal                               then return [node.text]
              when SQL::PrimaryKeyTableConstraint, SQL::UniqueTableConstraint
                node.columns.map(&.expression).select(SQL::Collate).map(&.collation)
              else
                [] of SQL::Name
              end
      names.compact_map(&.try(&.text))
    end

    # Reads *sql* and reports every name in it that can be a table's column.
    private def resolve(sql : String) : SQL::Statement?
      @positions.clear
      @reports.clear
      @joins.clear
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
      statement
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

    private def table_column(column : SQL::Name, table : TableInfo) : Nil
      position = position_in(table.list_of_column_names, column)
      own = source?(table) && position == @position
      report(column, Meaning.new(:table, 0, position || rowid_alias_of(table)), own ? replacement(column) : nil)
    end

    private def expression(node : SQL::Expression, table : TableInfo) : Nil
      node.column_references.each do |reference|
        column = reference.column
        if position_in(table.list_of_column_names, column) || RowidName.rowid?(table, column.value)
          table_column(column, table)
        elsif !reference.table && column.text.starts_with?('"')
          literal(column)
        end
      end
    end

    private def foreign_key(clause : SQL::ForeignKeyClause) : Nil
      own = @catalog.same?(@source.database) && clause.table.same?(@source.name)
      clause.columns.try(&.each do |column|
        position = position_in(@source.list_of_column_names, column) if own
        report(column, Meaning.new(:parent, 0, position), position == @position ? replacement(column) : nil)
      end)
    end

    private def table_definition(statement : SQL::CreateTable) : Nil
      table = table_for(statement.name)
      statement.columns.each do |column|
        table_column(column.name, table)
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
          constraint.columns.each { |column| table_column(column, table) }
          foreign_key(constraint.clause)
        end
      end
    end

    # TableParsing accepts a single-quoted key through one COLLATE.
    # Unlike a standalone index, its AST retains the literal node.
    private def key_expression(node : SQL::Expression, table : TableInfo) : Nil
      key = node.is_a?(SQL::Collate) ? node.operand : node
      if key.is_a?(SQL::Literal) && key.kind.string?
        table_column(SQL::Name.new(SQL::Parser.dequote(key.text), key.text), table)
      else
        expression(node, table)
      end
    end

    private def trigger_definition(statement : SQL::CreateTrigger) : Nil
      trigger = TriggerDefinition.new(statement.name.value, statement.table.value, statement, @catalog)
      database = @session.table_database_of(trigger) || raise SQLError.new("no such table: #{trigger.table_name}")
      @trigger_on_source = database.same?(@source.database) && statement.table.same?(@source.name)
      target = if table = @session.table(trigger.table_name, @session.schema_name_of(database))
                 TriggerTarget.for_table(table)
               elsif view = @session.view(trigger.table_name)
                 ViewWritePlan.target_of(@session, view)
               else
                 raise SQLError.new("no such table: #{trigger.table_name}")
               end
      statement.update_columns.try(&.each { |column| changed_column(column, target) })
      statement.body.each { |step| write_targets(step) }
      collect { TriggerProgram.new(trigger, target).compile(@session, ConflictAction::Default) }
    end

    # A name after UPDATE OF. C takes one that is no column as one that never changes.
    private def changed_column(column : SQL::Name, target : TriggerTarget) : Nil
      position = position_in(target.list_of_column_names, column)
      own = @trigger_on_source && position == @position
      report(column, Meaning.new(:table, 0, position), own ? replacement(column) : nil)
    end

    # The columns an INSERT or UPDATE of a trigger names outside expressions:
    # the INSERT list, what SET assigns, and what ON CONFLICT aims at.
    private def write_targets(step : SQL::Statement) : Nil
      return unless step.is_a?(SQL::Insert) || step.is_a?(SQL::Update)
      name = step.table.name.value
      schema = @session.schema_name_of(@catalog) unless @catalog.same?(@session.temp_database)
      if table = @session.table(name, schema)
        own = source?(table)
        target = TriggerTarget.for_table(table)
      elsif view = @session.view(name)
        own = false
        target = ViewWritePlan.target_of(@session, view)
      else
        return
      end
      if step.is_a?(SQL::Update)
        destinations(step.assignments, target, own)
        return
      end
      step.columns.try(&.each { |column| destination(column, target, own) })
      step.upserts.each do |upsert|
        if table
          upsert.target.try(&.each { |term| expression(term.expression, table) })
          upsert.target_where.try { |condition| expression(condition, table) }
        end
        upsert.assignments.try { |assignments| destinations(assignments, target, own) }
      end
    end

    private def destinations(assignments : Array(SQL::Assignment), target : TriggerTarget, own : Bool) : Nil
      assignments.each { |assignment| assignment.columns.each { |column| destination(column, target, own) } }
    end

    # C matches a destination by its name, so `rowid` stays.
    private def destination(column : SQL::Name, target : TriggerTarget, own : Bool) : Nil
      position = position_in(target.list_of_column_names, column)
      report(column, Meaning.new(:table, 0, position), own && position == @position ? replacement(column) : nil)
    end
  end
end
