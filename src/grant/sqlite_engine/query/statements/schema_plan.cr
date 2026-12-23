module Grant::SQLiteEngine::Query
  class Compiler
    # The whole plan of a top-level SELECT, for CREATE TABLE ... AS SELECT
    # (its column names and affinities) and the frame size it needs.
    def compile_plan(statement : SQL::SelectStatement) : {QueryPlan, Int32, Int32}
      plan = compile_query(statement, nil, nil)
      {plan, @slot_count, @aggregate_count}
    end
  end

  # CREATE TABLE, CREATE INDEX, CREATE VIEW, DROP and ALTER TABLE
  # (lang_createtable.html, lang_createindex.html, lang_createview.html,
  # lang_droptable.html, lang_altertable.html). Each runs as a write
  # statement and leaves the session's schema cache empty.
  class SchemaPlan < StatementPlan
    # collar: none, only PreparedQuery calls it; attached_schema_change_differential_spec.cr covers it through SQL
    def writes_files? : Bool
      !@changes_nothing
    end

    # Whether the statement was compiled to nothing (`changes_nothing?`).
    @changes_nothing = false

    # collar: none, PreparedQuery calls it; old_plan_locks_differential_spec.cr covers it through SQL
    def reads_only_noted_files? : Bool
      @changes_nothing
    end

    # collar: none, only #run and PreparedQuery call it; write_locks_differential_spec.cr covers it through SQL
    def list_of_files_written : Array(Database)
      return PreparedQuery::NO_FILES if @changes_nothing
      choose_target(@statement)
      # The TEMP schema holds triggers on every other database's tables,
      # which a RENAME or a DROP changes.
      @session.in_schema_order([@target, @session.temp_database].compact | files_of_dropped_rows)
    end

    # The files that the triggers of the foreign key actions of a DROP TABLE
    # write: sqlite3FkDropTable codes them with the DELETE of the table's rows.
    # collar: none, only #list_of_files_written calls it; write_locks_differential_spec.cr covers it through SQL
    private def files_of_dropped_rows : Array(Database)
      statement = @statement
      return PreparedQuery::NO_FILES unless statement.is_a?(SQL::Drop) && statement.kind.table? && @session.foreign_keys?
      table = @session.write_table(statement.name.value, schema_name)
      return PreparedQuery::NO_FILES unless table
      files_written_with(@session, table.database, &.drop(table))
    end

    def initialize(@session : Session, @statement : SQL::Statement, @text : String)
      statement = @statement
      case statement
      when SQL::CreateTable
        check_schema_name(statement.schema)
        note_files_of_query(statement)
      when SQL::CreateIndex
        check_schema_name(statement.schema)
      when SQL::CreateView
        raise UnsupportedSQL.new("TEMP views (the temp schema)") if statement.temporary
        check_schema_name(statement.schema)
      when SQL::Drop
        if (schema = statement.schema) && !@session.schema?(schema.value)
          # sqlite3LocateTable finds nothing in a schema the connection
          # lacks; IF EXISTS makes that no error.
          @drops_nothing = true
          return if statement.if_exists
          raise SQLError.new("no such #{statement.kind.to_s.downcase}: #{schema.value}.#{statement.name.value}")
        end
        prepare_foreign_keys(@session)
      when SQL::AlterTable
        if (schema = statement.schema) && !@session.schema?(schema.value)
          raise SQLError.new("no such table: #{schema.value}.#{statement.table.value}")
        end
      when SQL::CreateTrigger
        check_schema_name(statement.schema)
      when SQL::CreateVirtualTable
        raise UnsupportedSQL.new("virtual tables (CREATE VIRTUAL TABLE)")
      end
      note_files_checked(statement) if @changes_nothing = changes_nothing?
    end

    # The files whose schema tells that nothing is to do, which C's program
    # reads (sqlite3CodeVerifySchema): the one that has the object, or for a
    # DROP the one it names, or every file.
    # collar: none, only the constructor calls it; old_plan_locks_differential_spec.cr covers it through SQL
    private def note_files_checked(statement : SQL::Statement) : Nil
      if statement.is_a?(SQL::Drop)
        @session.note_schema_check(statement.schema.try(&.value))
      else
        choose_target(statement)
        @session.note_schema_check(schema_name)
      end
    end

    # CREATE TABLE ... AS compiles its SELECT when it runs. C compiles it with
    # the statement, unless the name is taken, and so locks what it reads.
    # collar: none, only the constructor calls it; write_locks_differential_spec.cr covers it through SQL
    private def note_files_of_query(statement : SQL::CreateTable) : Nil
      return unless query = statement.as_select
      return if found_in?(creation_database(statement.schema, statement.temporary), statement.name.value) { true }
      Compiler.new(@session).compile_plan(query)
    end

    private def check_schema_name(schema : SQL::Name?) : Nil
      return unless schema
      return if @session.schema?(schema.value)
      raise SQLError.new("unknown database #{schema.text}")
    end

    # The database the statement changes: the one it names; for CREATE
    # TABLE, temp when it says TEMP; for CREATE INDEX the database of its
    # table; for DROP the first database holding the object, temp first;
    # nil when none has it. A view goes to main.
    @target : Database? = nil

    # C's program has the file that was found when it was compiled: a name that
    # another file gets later does not lead a DROP or an ALTER there.
    # collar: none, only PreparedQuery calls it; used_files_recompile_differential_spec.cr covers it through SQL
    def found_its_file? : Bool
      return false if @target.nil?
      @statement.is_a?(SQL::Drop | SQL::AlterTable | SQL::CreateIndex)
    end

    private def choose_target(statement : SQL::Statement) : Nil
      return if found_its_file?
      schema = case statement
               when SQL::CreateTable, SQL::CreateIndex, SQL::Drop, SQL::AlterTable then statement.schema.try(&.value)
               end
      if schema
        @target = @session.database_named(schema)
        return
      end
      case statement
      when SQL::CreateTable
        @target = statement.temporary ? @session.temp_database! : @session.database
      when SQL::CreateIndex
        @target = @session.file_of_source(statement.table.value)
      when SQL::CreateView    then @target = @session.database
      when SQL::CreateTrigger then @target = trigger_database(statement)
      when SQL::AlterTable    then @target = @session.file_of_source(statement.table.value)
      when SQL::Drop
        name = statement.name.value
        @target = @session.list_of_databases.find do |candidate|
          candidate.page_count > 0 && candidate.schema.list_of_entries.any? do |entry|
            entry.object_name.compare(name, case_insensitive: true) == 0 && (entry.object_type == "trigger") == statement.kind.trigger?
          end
        end
      end
    end

    private def schema_name : String
      @session.schema_name_of(database)
    end

    # DROP ... IF EXISTS naming a schema the connection lacks.
    @drops_nothing = false

    # Prepares the implicit DELETE's actions even when the table is empty.
    def prepare_foreign_keys_with(preparation : ForeignKeyPreparation) : Nil
      statement = @statement
      return unless statement.is_a?(SQL::Drop) && statement.kind.table?
      if table = @session.write_table(statement.name.value, statement.schema.try(&.value))
        preparation.delete(table, dropping: true)
      end
    end

    def run(list_of_parameters : Array(Value)) : Array(Array(Value))
      return [] of Array(Value) if @drops_nothing
      return [] of Array(Value) if @changes_nothing
      statement = @statement
      # sqlite3FkDropTable codes a DELETE first, which sets changes().
      counts = statement.is_a?(SQL::Drop) && statement.kind.table? &&
               codes_implicit_delete?(statement.name.value, statement.schema.try(&.value))
      prepare_foreign_keys(@session) if counts
      files = list_of_files_written
      refuse_missing_name if @target.nil?
      @session.run_write(files, list_of_parameters, counts_changes: counts) do |run|
        choose_target(statement)
        case statement
        when SQL::CreateTable   then create_table(statement, run)
        when SQL::CreateIndex   then create_index(statement, run)
        when SQL::CreateView    then create_view(statement)
        when SQL::CreateTrigger then create_trigger(statement)
        when SQL::Drop          then statement.kind.trigger? ? drop_trigger(statement) : drop(statement, run)
        when SQL::AlterTable    then SchemaAlteration.new(@session, run, statement, @text, database).perform
        end
      rescue error : SchemaError
        raise SQLError.new(error.message || "schema error")
      rescue error : ConstraintViolation
        raise ConstraintError.new(error.message || "constraint failed")
      end
      @session.reset_schema
      # C's schema changes in memory with the file (OP_ParseSchema).
      @session.load_schemas
      [] of Array(Value)
    end

    # C refuses a name that no file has when it compiles the statement, so no
    # file is locked for it.
    # collar: none, only #run calls it; old_plan_locks_differential_spec.cr covers it through SQL
    private def refuse_missing_name : Nil
      statement = @statement
      case statement
      when SQL::AlterTable  then raise SQLError.new("no such table: #{statement.table.value}")
      when SQL::CreateIndex then raise SQLError.new("no such table: main.#{statement.table.value}")
      when SQL::Drop
        name = statement.name.value
        if statement.kind.table? && (schema_table = Session.schema_table_name(name, "main"))
          raise SQLError.new("table #{schema_table} may not be dropped")
        end
        raise SQLError.new("no such #{statement.kind.to_s.downcase}: #{name}")
      end
    end

    private def database : Database
      @target || @session.database
    end

    # Whether C codes no write for the statement, so it does nothing and
    # succeeds (with PRAGMA query_only on too): CREATE ... IF NOT EXISTS
    # naming an object C finds, or DROP ... IF EXISTS naming none.
    # Anything else runs as a write and meets its errors there.
    private def changes_nothing? : Bool
      statement = @statement
      case statement
      when SQL::CreateTable, SQL::CreateView
        # sqlite3StartTable: a table or a view of that name in the
        # database the statement creates in.
        return false unless statement.if_not_exists
        found_in?(creation_database(statement.schema, statement.temporary), statement.name.value) { |entry| entry.table? || entry.object_type == "view" }
      when SQL::CreateIndex
        # sqlite3CreateIndex: the table first, then an index of that name
        # in the table's database.
        return false unless statement.if_not_exists
        return false unless present?(statement.schema)
        table = @session.table(statement.table.value, statement.schema.try(&.value))
        return false unless table
        # C refuses an index on a system table before it looks at the name.
        return false if table.entry.object_name.downcase.starts_with?("sqlite_")
        found_in?(table.database, statement.name.value, &.index?)
      when SQL::CreateTrigger
        # sqlite3BeginTrigger: the table or view first, then a trigger of
        # that name.
        return false unless statement.if_not_exists
        return false unless present?(statement.table_schema)
        table_schema = statement.table_schema.try(&.value)
        # In any file, for a TEMP trigger: C looks in the schema it holds and
        # takes no lock, and no row of the table is read.
        table = @session.without_noting_files { @session.table(statement.table.value, table_schema) }
        return false unless table || @session.view(statement.table.value)
        database = creation_database(statement.schema, statement.temporary)
        # An unqualified trigger on a temp table goes to temp, as C places
        # it.
        temp_database = @session.existing_database_named("temp")
        database = temp_database if statement.schema.nil? && table && temp_database && table.database.same?(temp_database)
        found_in?(database, statement.name.value) { |entry| entry.object_type == "trigger" }
      when SQL::Drop
        return false unless statement.if_exists
        name = statement.name.value
        # The schema tables are always found, and refused on the write path.
        return false if statement.kind.table? && Session.schema_table_name(name, statement.schema.try(&.value) || "main")
        list_of_databases = if schema = statement.schema
                              [@session.existing_database_named(schema.value)].compact
                            else
                              @session.list_of_databases
                            end
        list_of_databases.none? do |database|
          found_in?(database, name) do |entry|
            case statement.kind
            when .index?   then entry.index?
            when .trigger? then entry.object_type == "trigger"
            else                entry.table? || entry.object_type == "view"
            end
          end
        end
      else
        false
      end
    end

    # The database a CREATE names, or temp for TEMP, else main; nil when
    # it names temp before the temp database exists.
    private def creation_database(schema : SQL::Name?, temporary : SQL::Name?) : Database?
      return @session.existing_database_named(schema.value) if schema
      temporary ? @session.existing_database_named("temp") : @session.database
    end

    # Whether *schema*, when given, names a database that exists (temp
    # included only once made), so a lookup in it makes nothing.
    private def present?(schema : SQL::Name?) : Bool
      schema.nil? || !@session.existing_database_named(schema.value).nil?
    end

    # Whether *database* holds an entry named *name* that the block accepts.
    private def found_in?(database : Database?, name : String, & : SchemaEntry -> Bool) : Bool
      return false unless database
      return false if database.page_count == 0
      database.schema.list_of_entries.any? { |entry| entry.object_name.compare(name, case_insensitive: true) == 0 && yield entry }
    end

    private def entry_named(name : String) : SchemaEntry?
      return if database.page_count == 0
      database.schema.list_of_entries.find { |entry| entry.object_name.compare(name, case_insensitive: true) == 0 }
    end

    # *written* is the name as the statement wrote it: sqlite3StartTable
    # reports a table or view that exists with %T, quotes and all.
    private def check_new_object(name : String, written : String, if_not_exists : Bool, kind : String) : Bool
      if existing = entry_named(name)
        return false if if_not_exists && existing.object_type == kind
        if existing.index?
          raise SQLError.new(kind == "index" ? "index #{name} already exists" : "there is already an index named #{name}")
        end
        if kind == "index"
          raise SQLError.new("there is already a table named #{name}")
        end
        raise SQLError.new("#{existing.object_type == "view" ? "view" : "table"} #{written} already exists")
      end
      if name.downcase.starts_with?("sqlite_")
        raise SQLError.new("object name reserved for internal use: #{name}")
      end
      true
    end

    private def create_table(statement : SQL::CreateTable, run : WriteRun) : Nil
      name = statement.name.value
      return unless check_new_object(name, statement.name.text, statement.if_not_exists, "table")
      if query = statement.as_select
        create_table_as(name, query, run)
        return
      end
      CheckGeneratedColumnsOfTable.for_new_table(@session, @text, database).perform
      database.create_table(@text, schema_name)
    end

    # CREATE TABLE ... AS SELECT: columns named and typed from the query
    # (createTableStmt), filled with its rows.
    private def create_table_as(name : String, query : SQL::SelectStatement, run : WriteRun) : Nil
      compiler = Compiler.new(@session)
      plan, slot_count, aggregate_count = compiler.compile_plan(query)
      names = Compiler.unique_names(plan.list_of_subquery_names || plan.list_of_column_names)
      sql = SchemaPlan.create_table_text(name, names, plan.list_of_column_affinities)
      database.create_table(sql)
      @session.reset_schema
      frame = Frame.new(slot_count, aggregate_count, run.list_of_parameters, @session)
      plan.producer.open(frame)
      rows = [] of Array(Value)
      while row = plan.producer.next_row(frame)
        rows << row
      end
      table = run.table(name, schema_name)
      run.silent = true
      begin
        rows.each { |each_row| run.insert_row(table, each_row.dup, nil, ConflictAction::Abort) }
      ensure
        run.silent = false
      end
    end

    TYPE_WORDS = {
      ExpressionAffinity::None    => "",
      ExpressionAffinity::Blob    => "",
      ExpressionAffinity::Text    => " TEXT",
      ExpressionAffinity::Numeric => " NUM",
      ExpressionAffinity::Integer => " INT",
      ExpressionAffinity::Real    => " REAL",
      ExpressionAffinity::FlexNum => " NUM",
    }

    # createTableStmt of build.c.
    def self.create_table_text(name : String, names : Array(String), affinities : Array(ExpressionAffinity)) : String
      size = names.sum { |column| identifier_length(column) + 5 } + identifier_length(name)
      separator, next_separator, finish = size < 50 ? {"", ",", ")"} : {"\n  ", ",\n  ", "\n)"}
      String.build do |io|
        io << "CREATE TABLE " << identifier(name) << '('
        names.each_with_index do |column, index|
          io << (index == 0 ? separator : next_separator)
          io << identifier(column) << TYPE_WORDS[affinities[index]? || ExpressionAffinity::None]
        end
        io << finish
      end
    end

    private def self.identifier_length(text : String) : Int32
      text.count('"') + text.size + 2
    end

    # identPut: quoted unless it is a plain word that is not a keyword.
    def self.identifier(text : String) : String
      plain = !text.empty? && !text[0].ascii_number? && text.each_char.all? { |char| char.ascii_alphanumeric? || char == '_' || char.ord >= 0x80 }
      plain &&= !SQL::Keywords::TABLE.has_key?(text.upcase)
      plain ? text : %("#{text.gsub('"', "\"\"")}")
    end

    # collar: none, #run reaches it; quoted_index_column_differential_spec.cr covers it there
    private def create_index(statement : SQL::CreateIndex, run : WriteRun) : Nil
      name = statement.name.value
      table_name = statement.table.value
      info = @session.target_source(table_name, schema_name) || raise SQLError.new("no such table: #{schema_name}.#{table_name}")
      raise SQLError.new("views may not be indexed") if info.is_a?(ViewInfo)
      if table_name.downcase.starts_with?("sqlite_")
        raise SQLError.new("table #{table_name} may not be indexed")
      end
      statement.columns.each do |term|
        expression = term.expression
        while expression.is_a?(SQL::Collate)
          expression = expression.operand
        end
        if expression.is_a?(SQL::ColumnReference) && expression.table.nil? && info.column_index(expression.column.value).nil?
          # A name in single quotes is a column's, never the rowid's.
          if expression.column.text.starts_with?('\'') || !RowidName.rowid?(info, expression.column.value)
            # A double-quoted name that is no column reads as a string
            # (DQS in DDL), which makes an expression index.
            next if expression.column.text.starts_with?('"')
            raise SQLError.new("no such column: #{expression.column.value}")
          end
        end
      end
      return unless check_new_object(name, statement.name.text, statement.if_not_exists, "index")
      database.create_index_from(@text, run)
      @session.count_schema_change
    end

    private def create_view(statement : SQL::CreateView) : Nil
      name = statement.name.value
      return unless check_new_object(name, statement.name.text, statement.if_not_exists, "view")
      database.pager.set_unset_schema_format(database.text_encoding)
      database.add_schema_row("view", name, name, 0_u32, "CREATE VIEW #{SchemaPlan.text_from_name(@text, statement.name)}")
      database.note_schema_change
      file = statement.schema.try { |schema| @session.database_named(schema.value) }
      file.count_schema_change if file && @session.attached?(file)
    end

    # The statement text from the object's (unqualified) name on, as
    # sqlite3EndTable stores it after "CREATE TABLE " or "CREATE VIEW ".
    def self.text_from_name(text : String, name : SQL::Name) : String
      tokenizer = SQL::Tokenizer.new(text)
      start = 0
      loop do
        token = tokenizer.next_token
        break if token.kind.end_of_input? || token.kind.illegal? || token.kind == SQL::TokenKind::As || token.kind.left_paren?
        start = token.start if tokenizer.text(token) == name.text
      end
      text.byte_slice(start)
    end

    private def drop(statement : SQL::Drop, run : WriteRun) : Nil
      name = statement.name.value
      entry = entry_named(name)
      case statement.kind
      when .table?
        if schema_table = Session.schema_table_name(name, schema_name)
          raise SQLError.new("table #{schema_table} may not be dropped")
        end
        unless entry && entry.table?
          if entry && entry.object_type == "view"
            raise SQLError.new("use DROP VIEW to delete view #{name}")
          end
          return if statement.if_exists
          raise SQLError.new("no such table: #{name}")
        end
        # sqlite3DropTable lets the sqlite_stat tables go (tableMayNotBeDropped).
        if name.downcase.starts_with?("sqlite_") && !name.downcase.starts_with?("sqlite_stat")
          raise SQLError.new("table #{entry.object_name} may not be dropped")
        end
        drop_table_rows(entry.object_name, run)
        # C drops each trigger, which writes the cookie, before the b-trees.
        has_a_trigger = database.schema.list_of_entries.any? do |other|
          other.object_type == "trigger" && other.table_name.compare(entry.object_name, case_insensitive: true) == 0
        end
        @session.check_no_other_statement_reads(cookie_written_in: has_a_trigger ? database : nil)
        database.drop(entry.object_name)
        drop_temp_triggers_of(entry.object_name)
        @session.lost_parents.drop_table(database, entry.object_name)
        # The rows still remembered are judged by the schema without the table.
        @session.reset_schema unless @session.lost_parents.empty?
      when .view?
        unless entry && entry.object_type == "view"
          if entry && entry.table?
            raise SQLError.new("use DROP TABLE to delete table #{name}")
          end
          return if statement.if_exists
          raise SQLError.new("no such view: #{name}")
        end
        database.drop(entry.object_name)
        drop_temp_triggers_of(entry.object_name)
      when .index?
        unless entry && entry.index?
          return if statement.if_exists
          raise SQLError.new("no such index: #{name}")
        end
        @session.check_no_other_statement_reads(cookie_written_in: database)
        database.drop(entry.object_name)
      end
    end

    # sqlite3FkDropTable: with foreign keys on, DROP TABLE first runs a
    # DELETE of every row when the table is a parent, or when one of its
    # own foreign keys is deferred (or PRAGMA defer_foreign_keys is on)
    # and the transaction holds deferred violations (OP_FkIfZero). Either
    # way the statement then sets changes(), to 0 when the DELETE was
    # skipped.
    private def codes_implicit_delete?(name : String, schema : String?) : Bool
      return false unless @session.foreign_keys?
      rules = @session.write_table(name, schema)
      return false unless rules
      return true unless @session.list_of_child_tables(rules).empty?
      rules.list_of_foreign_keys.any? { |rule| rule.deferred? || @session.defer_foreign_keys? }
    end

    # The DELETE of sqlite3FkDropTable: deleting a parent's rows runs the
    # children's actions, and a child row left without its parent fails
    # the DROP. A table that is no parent has its rows deleted, and counted by
    # changes(), only while a row of any table waits for its parent. C asks its
    # sum of violations for that, the engine the rows, as for a COMMIT (#491).
    private def drop_table_rows(name : String, run : WriteRun) : Nil
      return unless codes_implicit_delete?(name, schema_name)
      table = run.table(name, schema_name)
      return if @session.list_of_child_tables(table).empty? && !@session.commit_refused?
      rows = [] of {Int64?, Array(Value)}
      run.cursor_rows(table) { |rowid, row| rows << {rowid, row} }
      run.triggers_disabled = true
      begin
        rows.each { |rowid, row| run.delete_stored_row(table, rowid, row) }
      ensure
        run.triggers_disabled = false
      end
      unless @session.defer_foreign_keys?
        raise ConstraintError.new("FOREIGN KEY constraint failed") if run.leaves_an_orphan?
      end
    end
  end
end
