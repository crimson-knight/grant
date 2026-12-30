module Grant::SQLiteEngine::Query
  class Session
    # Collects bindings only while compiling a stored statement for ALTER TABLE.
    property schema_edit : SchemaEdit? = nil
    # SQLite 3.55 keeps double-quoted strings off through view validation.
    property? checking_drop_view = false
  end

  # Edits token identities from one parse. Expanded views have their own tokens,
  # even when their byte offsets and spelling match the statement being edited.
  class SchemaEdit
    enum Place
      Owner
      Parent
      Source
      Qualifier
      Destination
    end

    # Owners follow their table. Parents follow enforced keys even in legacy
    # mode. A query can name a table through its source, never through an alias.
    # collar: none, table_change_rules_spec.cr walks every binding and mode
    def self.renames?(place : Place, same_table : Bool, aliased : Bool, legacy : Bool, foreign_keys : Bool) : Bool
      return false unless same_table
      return true if place.owner?
      return foreign_keys || !legacy if place.parent?
      !legacy && !(place.qualifier? && aliased)
    end

    @target : SQL::Name?
    @positions = Hash(String, UInt32).new.compare_by_identity
    @edits = {} of UInt32 => {UInt32, String}
    @aliases = Set(FromEntry).new
    getter? owns_trigger = false

    # Records the source table and the new name for this catalog.
    def initialize(@session : Session, @catalog : Database, @source : TableInfo, target : SQL::Name)
      @target = target
      @legacy = @session.legacy_alter_table?
    end

    # Resolves double-quoted values before DROP COLUMN.
    def initialize(@session : Session, @catalog : Database, @source : TableInfo)
      @target = nil
      @legacy = false
    end

    # Resolves unqualified sources in the stored object's schema after CTE lookup.
    def fixed_schema : String?
      @session.schema_name_of(@catalog) unless @catalog.same?(@session.temp_database)
    end

    # Reports a FROM item after CTE and view lookup, including an explicit
    # alias with the same spelling as the underlying table.
    def from_entry(reference : SQL::TableSource, entry : FromEntry) : Nil
      return unless reference.is_a?(SQL::TableReference)
      @aliases << entry if reference.alias_name
      if table = entry.table
        mark(reference.name, :source, table.database)
      end
    end

    # Reports the selected entry for a qualified column, rowid or star.
    def bound_qualifier(name : SQL::Name, entry : FromEntry) : Nil
      if table = entry.table
        mark(name, :qualifier, table.database, @aliases.includes?(entry) || entry.excluded_row? || !name.same?(table.name))
      end
    end

    # Preserves a double-quoted string that fell back to text before the drop.
    def literal(name : SQL::Name) : Nil
      replace(name, "'#{name.value.gsub("'", "''")}'") unless @target
    end

    # Resolves a stored statement against the original schema.
    def rewrite(sql : String) : String
      previous = @session.schema_edit
      @session.schema_edit = self
      case statement = SQL::Parser.parse_schema(sql, @positions)
      when SQL::CreateView
        Compiler.new(@session).compile(statement.query) unless @legacy
      when SQL::CreateTrigger
        trigger(statement)
      when SQL::CreateTable
        mark(statement.name, :owner, @catalog)
        definition(statement, statement.name)
      when SQL::CreateIndex
        mark(statement.table, :owner, @catalog)
        definition(statement, statement.table)
      end
      return sql if @edits.empty?
      offset = 0_u32
      String.build do |output|
        @edits.keys.sort!.each do |start|
          size, text = @edits[start]
          output << sql.byte_slice(offset, start - offset) << text
          offset = start + size
        end
        output << sql.byte_slice(offset)
      end
    ensure
      @session.schema_edit = previous
    end

    private def replace(name : SQL::Name, text : String) : Nil
      start = @positions[name.text]? || return
      @edits[start] = {name.text.bytesize.to_u32, text}
    end

    private def mark(name : SQL::Name, place : Place, database : Database, aliased : Bool = false) : Nil
      target = @target || return
      same = database.same?(@source.database) && name.same?(@source.name)
      if SchemaEdit.renames?(place, same, aliased, @legacy, @session.foreign_keys?)
        replace(name, SchemaAlteration.quoted(target.value))
      end
    end

    # CHECK and index expressions each have just one possible source.
    private def definition(statement : SQL::Statement, owner : SQL::Name) : Nil
      table = @session.table(owner.value, @session.schema_name_of(@catalog)) || return
      waiting = statement.child_nodes
      while node = waiting.pop?
        case node
        when SQL::ForeignKeyClause
          mark(node.table, :parent, @catalog)
        when SQL::ColumnReference
          local_column(node, table, statement)
        when SQL::DefaultConstraint
          next
        else
          waiting.concat(node.child_nodes)
        end
      end
    end

    private def local_column(node : SQL::ColumnReference, table : TableInfo, statement : SQL::Statement) : Nil
      column = node.column
      if name = node.table
        target = @target || return
        return unless table.database.same?(@source.database) && name.same?(table.name) && name.same?(@source.name)
        if @legacy && !@session.writable_schema?
          label = statement.is_a?(SQL::CreateIndex) ? "index #{statement.name.value}" : "table #{target.value}"
          raise SQLError.new("error in #{label} after rename: no such column: #{name.value}.#{column.value}")
        end
        mark(name, :qualifier, table.database)
      elsif column.text.starts_with?('"') && !table.column_index(column.value) && !RowidName.rowid?(table, column.value)
        literal(column)
      end
    end

    private def trigger(statement : SQL::CreateTrigger) : Nil
      trigger = TriggerDefinition.new(statement.name.value, statement.table.value, statement, @catalog)
      database = @session.table_database_of(trigger) || return
      @owns_trigger = database.same?(@source.database) && statement.table.same?(@source.name)
      mark(statement.table, :owner, database)
      return if @legacy
      target = if table = @session.table(trigger.table_name, @session.schema_name_of(database))
                 TriggerTarget.for_table(table)
               elsif view = @session.view(trigger.table_name)
                 ViewWritePlan.target_of(@session, view)
               else
                 raise SQLError.new("no such table: #{trigger.table_name}")
               end
      statement.body.each do |step|
        next unless step.is_a?(SQL::Insert) || step.is_a?(SQL::Update) || step.is_a?(SQL::Delete)
        name = step.table.name
        schema = @session.schema_name_of(@catalog) unless @catalog.same?(@session.temp_database)
        if destination = @session.table(name.value, schema)
          mark(name, :destination, destination.database)
        end
      end
      TriggerProgram.new(trigger, target).compile(@session, ConflictAction::Default)
    end
  end
end
