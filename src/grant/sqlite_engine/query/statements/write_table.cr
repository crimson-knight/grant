module Grant::SQLiteEngine::Query
  # A conflict resolution as C applies it (OE_*): Default is the absence of
  # an ON CONFLICT clause.
  enum ConflictAction
    Default
    Rollback
    Abort
    Fail
    Ignore
    Replace
    Update

    def self.from(resolution : SQL::ConflictResolution?) : ConflictAction
      case resolution
      when Nil        then Default
      when .rollback? then Rollback
      when .abort?    then Abort
      when .fail?     then Fail
      when .ignore?   then Ignore
      else                 Replace
      end
    end
  end

  # What a write needs to know about one column beyond its definition.
  class ColumnRule
    getter position : Int32
    getter column_name : String
    # The NOT NULL constraint's conflict action, or nil without one.
    property not_null : ConflictAction? = nil
    property default_expression : SQL::Expression? = nil
    # The DEFAULT as the schema writes it: C tells `x`, "x" and 'x' apart.
    property default_text : String? = nil
    property generated_expression : SQL::Expression? = nil
    property? generated_stored = false

    def initialize(@position : Int32, @column_name : String)
    end

    def generated? : Bool
      !@generated_expression.nil?
    end
  end

  # One CHECK constraint: its name for the error message (the CONSTRAINT
  # name, or the text between its parentheses) and its expression.
  record CheckRule, constraint_name : String, expression : SQL::Expression

  # One index as constraint checks see it: C's conflict action, for a
  # partial index its WHERE, and the expressions of its expression terms
  # in key order.
  class IndexRule
    getter layout : IndexLayout
    getter conflict : ConflictAction
    getter where : SQL::Expression?
    # "t.a, t.b": the columns C's UNIQUE message lists.
    getter columns_text : String
    getter list_of_key_expressions : Array(SQL::Expression)

    def initialize(@layout : IndexLayout, @conflict : ConflictAction, @where : SQL::Expression?, @columns_text : String,
                   @list_of_key_expressions : Array(SQL::Expression) = [] of SQL::Expression)
    end

    def unique? : Bool
      @layout.unique?
    end
  end

  # One PRIMARY KEY or UNIQUE constraint of a CREATE TABLE: the position and
  # collation of each term, which sqlite3CreateIndex compares to tell whether
  # two constraints share an index, and its ON CONFLICT action.
  struct KeyConstraint
    getter list_of_terms : Array({Int32, Collation})
    getter conflict : ConflictAction
    getter? primary_key : Bool

    def initialize(@list_of_terms : Array({Int32, Collation}), @conflict : ConflictAction, @primary_key : Bool)
    end
  end

  # A FOREIGN KEY of a child table.
  class ForeignKeyRule
    getter child_table : String
    getter list_of_child_positions : Array(Int32)
    getter parent_table : String
    # The parent columns the clause names, or nil for the parent's primary key.
    getter list_of_parent_columns : Array(String)?
    getter on_delete : String
    getter on_update : String
    getter? deferred : Bool
    # Its place among the foreign keys the child table declares.
    getter ordinal : UInt32

    def initialize(@child_table : String, @list_of_child_positions : Array(Int32), @parent_table : String,
                   @list_of_parent_columns : Array(String)?, @on_delete : String, @on_update : String, @deferred : Bool,
                   @ordinal : UInt32)
    end
  end

  # A table's rules for writing rows, read from its CREATE TABLE: column
  # defaults, NOT NULL and generated columns, CHECK constraints, the rowid's
  # conflict action, the indexes in the order C checks them, and its
  # foreign keys.
  class WriteTable
    getter table_info : TableInfo
    getter layout : TableLayout
    getter list_of_columns : Array(ColumnRule)
    getter list_of_checks = [] of CheckRule
    getter list_of_indexes : Array(IndexRule)
    getter list_of_foreign_keys = [] of ForeignKeyRule
    getter rowid_conflict = ConflictAction::Default
    # The PRIMARY KEY's conflict action of a WITHOUT ROWID table, whose key
    # is the table b-tree's own (it has no separate index).
    getter primary_key_conflict = ConflictAction::Default
    # Where a WITHOUT ROWID table's PRIMARY KEY sits in `list_of_indexes`'
    # check order: C checks it as the index it was created as.
    getter primary_key_position = 0

    # The order unique keys are checked in without an upsert: every index,
    # with nil standing for a WITHOUT ROWID table's PRIMARY KEY.
    getter list_of_rules_in_check_order : Array(IndexRule?) do
      ordered = list_of_indexes.map(&.as(IndexRule?))
      ordered.insert(primary_key_position, nil) if without_rowid?
      ordered
    end
    # Compiled expressions, kept while the schema stays the same.
    property check_programs : Array(RowProgram)? = nil
    getter partial_programs = {} of String => RowProgram
    getter key_expression_programs = {} of String => RowProgram
    getter default_programs = {} of Int32 => RowProgram
    getter generated_programs = {} of Int32 => RowProgram

    def initialize(@table_info : TableInfo, @layout : TableLayout)
      definition = @table_info.definition
      @list_of_columns = definition.list_of_columns.map_with_index { |column, index| ColumnRule.new(index, column.column_name) }
      list_of_keys = [] of KeyConstraint
      sql = @table_info.entry.sql
      statement = sql ? SQL::Parser.parse_schema(sql) : nil
      if statement.is_a?(SQL::CreateTable)
        read_constraints(statement, list_of_keys)
        names = WriteTable.check_names(sql || "")
        @list_of_checks.map_with_index! do |check, index|
          CheckRule.new(names[index]? || check.constraint_name, check.expression)
        end
      end
      read_primary_key(list_of_keys) if without_rowid?
      read_strict_primary_key if definition.strict? && !without_rowid?
      rules = @table_info.list_of_indexes.map do |index|
        where, expressions = index_syntax(index)
        IndexRule.new(index, index_conflict(index, list_of_keys), where, columns_text(index), expressions)
      end
      # sqlite3CreateIndex links each new index at the head of the table's
      # list and keeps the REPLACE indexes at the end. An index moves there
      # when a constraint makes it REPLACE, ahead of the ones already there.
      replacing, others = rules.reverse.partition(&.conflict.replace?)
      replacing.sort_by! { |rule| -(deciding_offset(list_of_keys, key_terms(rule.layout)) || 0) }
      @list_of_indexes = others + replacing
      @primary_key_position = primary_key_slot(others, replacing, list_of_keys) if without_rowid?
    end

    # Where the PRIMARY KEY of a WITHOUT ROWID table goes among the other
    # indexes (*others*, then *replacing*). It is the automatic index whose
    # number sqlite_master lacks (its b-tree is the table's), so the indexes
    # created after it (higher numbers, then CREATE INDEX) are ahead of it.
    # A REPLACE key is ahead of the indexes that became REPLACE before it.
    private def primary_key_slot(others : Array(IndexRule), replacing : Array(IndexRule), list_of_keys : Array(KeyConstraint)) : Int32
      if @primary_key_conflict.replace? && (key = list_of_keys.find(&.primary_key?))
        decided = deciding_offset(list_of_keys, key.list_of_terms) || 0
        newer = replacing.count { |rule| (deciding_offset(list_of_keys, key_terms(rule.layout)) || 0) > decided }
        return others.size + newer
      end
      prefix = "sqlite_autoindex_#{name}_"
      numbers = (others + replacing).compact_map do |rule|
        object_name = rule.layout.entry.object_name
        object_name.starts_with?(prefix) ? object_name[prefix.size..].to_i? : nil
      end.to_set
      key_number = (1..).find { |number| !numbers.includes?(number) } || 1
      others.count do |rule|
        object_name = rule.layout.entry.object_name
        number = object_name.starts_with?(prefix) ? object_name[prefix.size..].to_i? : nil
        number.nil? || number > key_number
      end
    end

    def name : String
      @table_info.name
    end

    # The database holding the table (main or temp).
    def database : Database
      @table_info.database
    end

    def definition : TableDefinition
      @table_info.definition
    end

    def rowid_alias : Int32?
      @table_info.rowid_alias
    end

    def without_rowid? : Bool
      @table_info.without_rowid?
    end

    # True when a foreign key names this table as its parent with an ON
    # UPDATE or ON DELETE action that writes rows (CASCADE, SET NULL, SET
    # DEFAULT): changing a row of this table can then change other rows,
    # of this table too (through the child table's triggers or a
    # self-reference). Read from the schema, whatever PRAGMA foreign_keys
    # says when the statement runs.
    def has_writing_foreign_key_actions?(session : Session) : Bool
      session.list_of_child_tables(self).any? do |child|
        child.list_of_foreign_keys.any? do |rule|
          rule.parent_table.compare(@table_info.name, case_insensitive: true) == 0 &&
            (WRITING_ACTIONS.includes?(rule.on_update) || WRITING_ACTIONS.includes?(rule.on_delete))
        end
      end
    end

    # The foreign key actions that change child rows.
    WRITING_ACTIONS = {"CASCADE", "SET NULL", "SET DEFAULT"}

    def has_generated_columns? : Bool
      @list_of_columns.any?(&.generated?)
    end

    def list_of_index_layouts : Array(IndexLayout)
      @table_info.list_of_indexes
    end

    # convertToWithoutRowidTable: every PRIMARY KEY column without a NOT
    # NULL of its own is NOT NULL (ABORT).
    private def read_primary_key(list_of_keys : Array(KeyConstraint)) : Nil
      key_names = definition.list_of_primary_key_columns.map(&.downcase)
      @list_of_columns.each do |rule|
        next unless key_names.includes?(rule.column_name.downcase)
        rule.not_null ||= ConflictAction::Abort
      end
      return unless key = list_of_keys.find(&.primary_key?)
      @primary_key_conflict = shared_conflict(list_of_keys, key.list_of_terms)
    end

    # sqlite3EndTable: in a STRICT table every PRIMARY KEY column but the
    # rowid alias is NOT NULL (ABORT).
    private def read_strict_primary_key : Nil
      key_names = definition.list_of_primary_key_columns.map(&.downcase)
      @list_of_columns.each_with_index do |rule, position|
        next if position == @table_info.rowid_alias
        next unless key_names.includes?(rule.column_name.downcase)
        rule.not_null ||= ConflictAction::Abort
      end
    end

    # The expression a DEFAULT stores. A name without parentheses is text,
    # quoted or not, but for a bare TRUE or FALSE (parse.y's `DEFAULT id`).
    # collar: none, only #read_constraints calls it; default_name_differential_spec.cr covers it through SQL
    protected def self.default_expression_of(constraint : SQL::DefaultConstraint) : SQL::Expression
      value = constraint.value
      return value unless constraint.form.identifier? && value.is_a?(SQL::ColumnReference)
      return value if value.column.text.downcase.in?("true", "false")
      SQL::Literal.new(SQL::LiteralKind::String, "'#{value.column.value.gsub("'", "''")}'")
    end

    # collar: none, only the constructor calls it; default_name_differential_spec.cr covers the change through SQL
    private def read_constraints(statement : SQL::CreateTable, list_of_keys : Array(KeyConstraint)) : Nil
      statement.columns.each_with_index do |column_syntax, position|
        rule = @list_of_columns[position]? || next
        constraint_name = nil
        column_syntax.constraints.each do |constraint|
          case constraint
          when SQL::ConstraintName
            constraint_name = constraint.name.value
          when SQL::NotNullConstraint
            rule.not_null = ConflictAction.from(constraint.conflict)
          when SQL::DefaultConstraint
            rule.default_expression = WriteTable.default_expression_of(constraint)
            rule.default_text = constraint.value.to_sql
          when SQL::GeneratedConstraint
            rule.generated_expression = constraint.expression
            rule.generated_stored = constraint.storage.try(&.same?("STORED")) || false
          when SQL::CheckColumnConstraint
            @list_of_checks << CheckRule.new(constraint_name || "", constraint.expression)
          when SQL::PrimaryKeyColumnConstraint
            conflict = ConflictAction.from(constraint.conflict)
            if position == @table_info.rowid_alias
              @rowid_conflict = conflict
            else
              list_of_keys << KeyConstraint.new([column_term(position)], conflict, true)
            end
          when SQL::UniqueColumnConstraint
            list_of_keys << KeyConstraint.new([column_term(position)], ConflictAction.from(constraint.conflict), false)
          when SQL::ReferencesConstraint
            add_foreign_key([position], constraint.clause)
          when SQL::DeferrableConstraint
            if last = @list_of_foreign_keys.last?
              @list_of_foreign_keys[-1] = ForeignKeyRule.new(last.child_table, last.list_of_child_positions, last.parent_table,
                last.list_of_parent_columns, last.on_delete, last.on_update, WriteTable.deferred?(constraint.deferrability), last.ordinal)
            end
          end
        end
      end
      statement.constraints.each do |constraint|
        case constraint
        when SQL::PrimaryKeyTableConstraint
          terms = constraint_terms(constraint.columns)
          conflict = ConflictAction.from(constraint.conflict)
          if terms.size == 1 && terms[0][0] == @table_info.rowid_alias
            @rowid_conflict = conflict
          else
            list_of_keys << KeyConstraint.new(terms, conflict, true)
          end
        when SQL::UniqueTableConstraint
          list_of_keys << KeyConstraint.new(constraint_terms(constraint.columns), ConflictAction.from(constraint.conflict), false)
        when SQL::CheckTableConstraint
          @list_of_checks << CheckRule.new("", constraint.expression)
        when SQL::ForeignKeyTableConstraint
          positions = constraint.columns.map do |column|
            @table_info.column_index(column.value) || raise SQLError.new("unknown column \"#{column.value}\" in foreign key definition")
          end
          add_foreign_key(positions, constraint.clause)
        end
      end
      # convertToWithoutRowidTable makes the index of an INTEGER PRIMARY KEY
      # after every UNIQUE constraint's.
      if without_rowid? && definition.integer_primary_key_candidate
        keys, others = list_of_keys.partition(&.primary_key?)
        list_of_keys.replace(others + keys)
      end
    end

    # The column at *position* as a constraint term with no COLLATE.
    private def column_term(position : Int32) : {Int32, Collation}
      {position, @table_info.list_of_collations[position]}
    end

    # Each term's column and collation: the COLLATE written for the term, or
    # its column's own. A quoted string names a column here (sqlite3StringToId).
    private def constraint_terms(terms : Array(SQL::OrderingTerm)) : Array({Int32, Collation})
      terms.map do |term|
        expression = term.expression
        collation = nil
        while expression.is_a?(SQL::Collate)
          collation ||= Collation.named?(expression.collation.value)
          expression = expression.operand
        end
        column_name = if expression.is_a?(SQL::ColumnReference)
                        expression.column.value
                      elsif expression.is_a?(SQL::Literal)
                        SQL::Parser.dequote(expression.text)
                      end
        position = column_name ? @table_info.column_index(column_name) : nil
        next {IndexLayout::EXPRESSION, Collation::Binary} unless position
        {position, collation || @table_info.list_of_collations[position]}
      end
    end

    # The key terms of *index* as a constraint names them.
    private def key_terms(index : IndexLayout) : Array({Int32, Collation})
      index.list_of_key_positions.map_with_index { |position, offset| {position, index.comparator.list_of_key_columns[offset].collation} }
    end

    private def add_foreign_key(positions : Array(Int32), clause : SQL::ForeignKeyClause) : Nil
      on_delete = clause.actions.find(&.event.==("DELETE")).try(&.action) || "NO ACTION"
      on_update = clause.actions.find(&.event.==("UPDATE")).try(&.action) || "NO ACTION"
      @list_of_foreign_keys << ForeignKeyRule.new(name, positions, clause.table.value, clause.columns.try(&.map(&.value)),
        on_delete, on_update, WriteTable.deferred?(clause.deferrability), @list_of_foreign_keys.size.to_u32)
    end

    def self.deferred?(deferrability : SQL::Deferrability?) : Bool
      return false unless deferrability
      !deferrability.negated && deferrability.initially == "DEFERRED"
    end

    private def index_conflict(index : IndexLayout, list_of_keys : Array(KeyConstraint)) : ConflictAction
      return ConflictAction::Default unless index.unique? && index.entry.sql.nil?
      shared_conflict(list_of_keys, key_terms(index))
    end

    # The offset in *list_of_keys* of the constraint that gives the index on
    # *terms* its conflict action: constraints with the same terms share one
    # index, which takes the first ON CONFLICT clause any of them writes. Nil
    # when none writes one.
    private def deciding_offset(list_of_keys : Array(KeyConstraint), terms : Array({Int32, Collation})) : Int32?
      list_of_keys.index { |constraint| !constraint.conflict.default? && constraint.list_of_terms == terms }
    end

    # The conflict action of the index the constraints on *terms* share.
    private def shared_conflict(list_of_keys : Array(KeyConstraint), terms : Array({Int32, Collation})) : ConflictAction
      offset = deciding_offset(list_of_keys, terms)
      offset ? list_of_keys[offset].conflict : ConflictAction::Default
    end

    # A CREATE INDEX's WHERE and the expressions of its expression terms
    # (the positions `IndexLayout::EXPRESSION` marks), in key order.
    private def index_syntax(index : IndexLayout) : {SQL::Expression?, Array(SQL::Expression)}
      expressions = [] of SQL::Expression
      sql = index.entry.sql
      return {nil, expressions} unless sql && index.needs_evaluation?
      statement = SQL::Parser.parse_schema(sql)
      return {nil, expressions} unless statement.is_a?(SQL::CreateIndex)
      statement.columns.each_with_index do |term, position|
        next unless index.list_of_key_positions[position]? == IndexLayout::EXPRESSION
        expression = term.expression
        expression = expression.operand if expression.is_a?(SQL::Collate)
        expressions << expression
      end
      {statement.where, expressions}
    end

    private def columns_text(index : IndexLayout) : String
      index.list_of_key_positions.map do |position|
        position >= 0 ? "#{name}.#{@list_of_columns[position].column_name}" : "#{name}.<expr>"
      end.join(", ")
    end

    # The name each CHECK constraint of *sql* carries in C's message, in
    # declaration order: its CONSTRAINT name, or its text between the
    # parentheses (sqlite3AddCheckConstraint). A CONSTRAINT name holds until
    # the next column or table constraint.
    #
    # The text goes through sqlite3Dequote: text that opens with a quote
    # character becomes what that quoted span holds, so CHECK ("rating" >= 0)
    # is named rating; other text is kept whole.
    def self.check_names(sql : String) : Array(String)
      tokenizer = SQL::Tokenizer.new(sql)
      tokens = [] of SQL::Token
      loop do
        token = tokenizer.next_token
        break if token.kind.end_of_input? || token.kind.illegal?
        tokens << token
      end
      names = [] of String
      depth = 0
      constraint_name = nil
      index = 0
      while index < tokens.size
        token = tokens[index]
        case token.kind
        when .left_paren?  then depth += 1
        when .right_paren? then depth -= 1
        when .comma?
          constraint_name = nil if depth == 1
        when .constraint?
          if depth == 1 && (name_token = tokens[index + 1]?)
            constraint_name = SQL::Parser.dequote(tokenizer.text(name_token))
            index += 1
          end
        when .check?
          if depth == 1 && (open = tokens[index + 1]?) && open.kind.left_paren?
            level = 0
            close = index + 1
            while close < tokens.size
              level += 1 if tokens[close].kind.left_paren?
              level -= 1 if tokens[close].kind.right_paren?
              break if level == 0
              close += 1
            end
            close_token = tokens[close]? || break
            start = open.start + 1
            text = sql.byte_slice(start, close_token.start - start).strip
            names << (constraint_name || WriteTable.dequoted(text))
            index = close
          end
        end
        index += 1
      end
      names
    end

    # util.c sqlite3Dequote: the content of the quoted span *text* opens
    # with (a doubled closing quote stands for one), or *text* unchanged
    # when it does not open with a quote character.
    def self.dequoted(text : String) : String
      opening = text[0]?
      return text unless opening && opening.in?('"', '\'', '`', '[')
      closing = opening == '[' ? ']' : opening
      reader = Char::Reader.new(text)
      reader.next_char
      String.build do |io|
        while reader.has_next?
          char = reader.current_char
          if char == closing
            break unless reader.peek_next_char == closing
            reader.next_char
          end
          io << char
          reader.next_char
        end
      end
    end
  end
end
