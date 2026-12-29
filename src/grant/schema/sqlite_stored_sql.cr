# The tokenizer of CREATE statements and the parser. They depend on nothing
# else of the engine, so the C library path loads them without the engine.
require "../sqlite_engine/create_statement"
require "../sqlite_engine/sql"
require "./index_definition"

module Grant::Schema
  # Reads the CREATE statements SQLite keeps in `sqlite_schema`, token by
  # token, so quoted names, comments and any spacing read as SQLite reads
  # them. What Grant writes again (a renamed index, a dump) is taken from
  # that text: a part Grant does not model stays in it (#457, #476, #477).
  # :nodoc:
  module SqliteStoredSql
    alias Token = Grant::SQLiteEngine::CreateStatement::Token

    # One entry between the parentheses of a CREATE INDEX: its *tokens* and
    # its text without ASC or DESC, and whether it sorts descending.
    record IndexTerm, tokens : Array(Token), sql : ::String, descending : Bool do
      # The collation written for the entry as a whole, or nil.
      # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
      def collation : ::String?
        words = SqliteStoredSql.unwrap(tokens)
        return unless words.size >= 3 && words[-2].keyword?("COLLATE")
        SqliteStoredSql.unquote(words[-1].text)
      end

      # The entry's text without parentheses around the whole of it.
      # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms through .index_parts
      def expression : ::String
        words = SqliteStoredSql.unwrap(tokens)
        text = sql.byte_slice(words.first.start - tokens.first.start, words.last.finish - words.first.start)
        # Without them, NULL would read as a column of that name.
        return "(#{text})" if words.size == 1 && SqliteStoredSql.value_word?(words.first)
        return text unless words.size >= 3 && words[-2].keyword?("COLLATE")
        value = SqliteStoredSql.unwrap(words[0...-2])
        return text unless value.size == 1 && SqliteStoredSql.value_word?(value.first)
        "(#{value.first.text}) COLLATE #{words[-1].text}"
      end

      # Returns the operand inside the parentheses and collation clauses.
      # collar: none, a yes or no without bounds; sqlite_index_text_spec.cr covers both
      def operand : Array(Token)
        words = SqliteStoredSql.unwrap(tokens)
        collated = false
        while words.size >= 3 && words[-2].keyword?("COLLATE")
          inner = SqliteStoredSql.unwrap(words[0...-2])
          # sqlite3StringToId promotes a string through at most one COLLATE.
          return words if collated && inner.size == 1 && inner.first.text.starts_with?('\'')
          words = inner
          collated = true
        end
        words
      end

      # Tests the base column through every surrounding COLLATE.
      # collar: none, sqlite_index_rules_spec.cr checks column and expression operands
      def column?(name : ::String) : Bool
        words = operand
        # NULL without quotes is the value, also beside a column of that name.
        words.size == 1 && !words.first.keyword?("NULL") && Grant::SQLiteEngine::SQL::Name.same?(SqliteStoredSql.unquote(words.first.text), name)
      end
    end

    # The entries of a CREATE INDEX in key order, and its WHERE condition.
    record IndexParts, terms : Array(IndexTerm), where : ::String?

    # Words that start a table constraint in place of a column's name.
    TABLE_CONSTRAINTS = %w[CONSTRAINT PRIMARY UNIQUE CHECK FOREIGN]

    # Reads the ordered index entries and optional partial condition.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.index_parts(create_sql : ::String) : IndexParts
      list_of_entries, after = entries(create_sql)
      raise unreadable_index(create_sql) if list_of_entries.empty? || list_of_entries.any?(&.empty?)
      list_of_orders = written_orders(create_sql)
      list_of_orders = nil unless list_of_orders.try(&.size) == list_of_entries.size
      terms = list_of_entries.map_with_index do |tokens, position|
        last = tokens.last
        ordered = tokens.size > 1 && (last.keyword?("DESC") || last.keyword?("ASC"))
        # `desc` alone, or after an operator or COLLATE, is a name.
        ordered &&= !list_of_orders[position].none? if list_of_orders
        descending = ordered && last.keyword?("DESC")
        tokens = tokens[0...-1] if ordered
        IndexTerm.new(tokens, text_of(create_sql, tokens), descending)
      end
      where = after.first?.try(&.keyword?("WHERE")) && after.size > 1 ? text_of(create_sql, after[1..]) : nil
      IndexParts.new(terms, where)
    end

    # The ASC or DESC of each of the entries, or nil for a text that
    # Grant's parser cannot read.
    # collar: none, .index_parts reaches it; sqlite_index_text_spec.cr covers it there
    private def self.written_orders(create_sql : ::String) : Array(Grant::SQLiteEngine::SQL::SortOrder)?
      index = Grant::SQLiteEngine::SQL::Parser.parse_schema(create_sql).as?(Grant::SQLiteEngine::SQL::CreateIndex)
      index.try(&.columns.map(&.order))
    rescue Grant::SQLiteEngine::Error
      nil
    end

    # Words that are a value where no column has that name.
    VALUE_WORDS = %w[NULL TRUE FALSE]

    # collar: none, a yes or no without bounds; sqlite_index_text_spec.cr covers both through .index_parts
    # Tests whether a bare token can stand for a literal value.
    def self.value_word?(token : Token) : Bool
      VALUE_WORDS.any? { |word| token.keyword?(word) }
    end

    # *create_sql* with the index's name replaced by *quoted_name*, and
    # every other byte kept.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.rename_index(create_sql : ::String, quoted_name : ::String) : ::String
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(create_sql)
      position = (tokens.index(&.keyword?("INDEX")) || raise unreadable_index(create_sql)) + 1
      position += 3 if tokens[position]?.try(&.keyword?("IF")) && tokens[position + 1]?.try(&.keyword?("NOT"))
      name = tokens[position]? || raise unreadable_index(create_sql)
      raise unreadable_index(create_sql) if name.text == "("
      last = tokens[position + 1]?.try(&.text.==(".")) ? tokens[position + 2]? || name : name
      raise unreadable_index(create_sql) if last.text == "("
      "#{create_sql.byte_slice(0, name.start)}#{quoted_name}#{create_sql.byte_slice(last.finish)}"
    end

    # *create_sql*, a CREATE INDEX, as it reads once the column *old* of its
    # table is named *new*. The name in a text, in a comment or as the name of
    # something else stays. No column has the name *new* yet, so `"new"`
    # stands for that text, and is put in single quotes as SQLite does (#519).
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.rename_index_column(create_sql : ::String, old : ::String, new : ::String) : ::String
      index = parsed_index(create_sql, old) || return create_sql
      column = quote_name(new)
      list_of_references = references(index)
      found = list_of_references.map(&.column).select(&.same?(old)).compact_map { |name| place(name, column) }
      unless Grant::SQLiteEngine::SQL::Name.same?(old, new)
        texts = list_of_references.select(&.table.nil?).map(&.column).select { |name| name.text.starts_with?('"') && name.same?(new) }
        found.concat(texts.compact_map { |name| place(name, "'#{name.value.gsub('\'', "''")}'") })
      end
      # A text that is a whole entry is the column's name to SQLite.
      index_parts(create_sql).terms.each do |term|
        words = term.operand
        found << {words.first.start.to_u32, words.first.finish.to_u32, column} if words.size == 1 && words.first.text.starts_with?('\'') && same_name?(words.first, old)
      end
      replace(create_sql, found)
    end

    # *create_sql*, a CREATE INDEX on the table *old*, as it reads once that
    # table is named *new*.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.rename_index_table(create_sql : ::String, old : ::String, new : ::String) : ::String
      table_edit(create_sql, old, new).first
    end

    # Returns the rewritten index and whether its expressions qualify a
    # column with the old table. Legacy ALTER leaves such a qualifier stale.
    # collar: none, sqlite_index_text_spec.cr checks both plans and failed recreation
    def self.table_edit(create_sql : ::String, old : ::String, new : ::String) : {::String, Bool}
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(create_sql)
      open = tokens.index { |token| token.text == "(" } || return {create_sql, false}
      raise unreadable_index(create_sql) if open == 0 || tokens[open - 1].keyword?("ON")
      table = quote_name(new)
      found = [{tokens[open - 1].start.to_u32, tokens[open - 1].finish.to_u32, table}]
      if index = parsed_index(create_sql, old)
        found.concat(references(index).compact_map(&.table).select(&.same?(old)).compact_map { |name| place(name, table) })
      end
      {replace(create_sql, found), found.size > 1}
    end

    # The parsed *create_sql* of *owner*, such as `the index 'i'`. Grant's
    # parser may refuse text that the C library takes (parentheses nested over
    # 1,000 deep). Then it is nil when *name* appears nowhere in *part*, so
    # nothing there can mean it; otherwise it raises `InvalidDefinition`.
    # collar: none, .rename_index_column reaches it; sqlite_index_text_spec.cr covers both there
    def self.parsed(create_sql : ::String, name : ::String, part : ::String, owner : ::String) : Grant::SQLiteEngine::SQL::Statement?
      Grant::SQLiteEngine::SQL::Parser.parse_schema(create_sql)
    rescue error : Grant::SQLiteEngine::Error
      return unless without_quotes(part).includes?(without_quotes(name))
      raise InvalidDefinition.new("Cannot read #{owner}, which may use '#{name}': #{error.message}")
    end

    private def self.parsed_index(create_sql : ::String, name : ::String, owner : ::String = index_owner(create_sql)) : Grant::SQLiteEngine::SQL::CreateIndex?
      parsed(create_sql, name, create_sql.partition('(').last, owner).as?(Grant::SQLiteEngine::SQL::CreateIndex)
    end

    # The index *create_sql* as an error or a log line names it.
    # collar: none, one text for each index; sqlite_column_use_spec.cr covers it through SqliteColumnUse
    def self.index_owner(create_sql : ::String) : ::String
      "the index '#{Grant::SQLiteEngine::CreateStatement.index(create_sql).object_name}'"
    end

    # True when an entry or the condition of *create_sql*, a CREATE INDEX,
    # names the column *name*. The table has that column, so a word in double
    # quotes names it too. A text, a comment, a function or another table's
    # name does not.
    # collar: none, SQL text has no bounds; sqlite_column_use_spec.cr covers its forms through SqliteColumnUse
    def self.names_column?(create_sql : ::String, name : ::String, owner : ::String) : Bool
      index = parsed_index(create_sql, name, owner) || return false
      references(index).any?(&.column.same?(name))
    end

    # What comes before the condition in `.condition_index`.
    CONDITION_START = "CREATE INDEX i ON t (1) WHERE ("

    # A CREATE INDEX with the key list *entries* of a table constraint, so that
    # one reader answers for both. The line end closes a `--` comment.
    def self.key_index(entries : ::String) : ::String
      "CREATE INDEX i ON t (#{entries}\n)"
    end

    # A CREATE INDEX with *expression*, of a CHECK or a generated column, as its condition.
    def self.condition_index(expression : ::String) : ::String
      "#{CONDITION_START}#{expression}\n)"
    end

    # *text*, a column or constraint, with `t.a` in its expressions written as
    # `a`. An expression there can name columns of its own table only, and the
    # table has another name while Grant rebuilds it.
    # collar: none, SQL text has no bounds; sqlite_column_use_spec.cr covers its forms
    def self.without_qualifiers(text : ::String, table : ::String, owner : ::String) : ::String
      found = [] of {UInt32, UInt32, ::String}
      parentheses(text) do |tokens, inside, words, start|
        next unless words.last?.try { |word| word.keyword?("CHECK") || word.keyword?("AS") } && inside.includes?('.')
        index = parsed_index(condition_index(inside), table, owner) || next
        shift = CONDITION_START.bytesize.to_u32
        references(index).each do |reference|
          first = (reference.schema || reference.table).try(&.start) || next
          name = reference.column
          finish = name.start || next
          # `t.'a'` names the column; `'a'` alone would be a text.
          column = ""
          if name.text.starts_with?('\'')
            column = quote_name(name.value)
            finish += name.text.bytesize
          end
          found << {start + first - shift, start + finish - shift, column}
        end
      end
      replace(text, found)
    end

    # Yields for each outermost pair of parentheses in *text*: all its tokens,
    # the text inside the pair, the tokens before it, and where that text starts, in
    # bytes. AUTOINCREMENT, which a primary key may end with, is left out.
    # collar: none, SqliteColumnUse reaches it; sqlite_column_use_spec.cr covers it there
    def self.parentheses(text : ::String, & : Array(Token), ::String, Array(Token), UInt32 ->) : Nil
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(text)
      depth = 0_u32
      open = 0_u32
      tokens.each_with_index do |token, position|
        if token.text == "("
          open = position.to_u32 if depth == 0
          depth += 1
        elsif token.text == ")" && depth > 0
          depth -= 1
          next if depth > 0
          last = tokens[position - 1]
          start = tokens[open].finish
          finish = last.keyword?("AUTOINCREMENT") ? last.start : token.start
          yield tokens, text.byte_slice(start, finish - start), tokens[0...open], start.to_u32
        end
      end
    end

    # The text inside the first parentheses of *text*, or nil without them.
    # collar: none, .parentheses does the work; table_rebuild_scanner_spec.cr covers it through Scanner.check_expression
    def self.first_parentheses(text : ::String) : ::String?
      parentheses(text) { |_, inside| return inside }
    end

    # The columns of the first list in *text*, a UNIQUE or FOREIGN KEY, by `SQL::Name.key`.
    # An entry of more than one word is given as it is written.
    # collar: none, SQL text has no bounds; table_rebuild_scanner_spec.cr covers its forms through Scanner.fk_columns
    def self.key_columns(text : ::String) : Array(::String)
      entries(text).first.reject(&.empty?).map do |tokens|
        words = unwrap(tokens)
        Grant::SQLiteEngine::SQL::Name.key(words.size == 1 ? unquote(words.first.text) : text_of(text, tokens))
      end
    end

    # A column or table constraint in a CREATE TABLE, and the comments
    # written before and after it.
    record TableItem, text : ::String, before : ::String, after : ::String

    # The columns and constraints of *create_sql* in order, and what follows
    # the closing parenthesis; nil when it has no closed parentheses.
    # collar: none, SQL text has no bounds; table_rebuild_spec.cr covers its forms
    def self.table_items(create_sql : ::String) : {Array(TableItem), ::String}?
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(create_sql)
      open = tokens.index { |token| token.text == "(" } || return
      close = open + (closing(tokens[open..]) || return)
      list_of_items = [] of TableItem
      depth = 0_u32
      first = open + 1
      done = tokens[open].finish
      (open + 1).upto(close) do |position|
        token = tokens[position]
        if depth == 0 && token.text.in?(",", ")")
          constraints(tokens[first...position]).each do |words|
            list_of_items << TableItem.new(text_of(create_sql, words), create_sql.byte_slice(done, words.first.start - done).strip, "")
            done = words.last.finish
          end
          comment = create_sql.byte_slice(done, token.start - done).strip
          list_of_items[-1] = list_of_items.last.copy_with(after: comment) unless comment.empty? || list_of_items.empty?
          first = position + 1
          done = token.finish
        else
          depth += 1 if token.text == "("
          depth -= 1 if token.text == ")"
        end
      end
      {list_of_items, create_sql.byte_slice(tokens[close].finish).strip}
    end

    # True for a word that starts a table constraint where a column could stand.
    # collar: none, a yes or no without bounds; sqlite_column_use_spec.cr covers both through SqliteColumnUse
    def self.table_constraint?(token : Token) : Bool
      TABLE_CONSTRAINTS.any? { |word| token.keyword?(word) }
    end

    # *entry* of a CREATE TABLE as its constraints: SQLite takes `CHECK (a) CHECK (b)`,
    # without a comma, as two table constraints. A column keeps all of its own.
    # collar: none, .table_items reaches it; table_rebuild_spec.cr covers it there
    private def self.constraints(entry : Array(Token)) : Array(Array(Token))
      return [] of Array(Token) if entry.empty?
      return [entry] unless table_constraint?(entry.first)
      groups = [[] of Token]
      depth = 0_u32
      complete = false
      entry.each do |token|
        if depth == 0 && table_constraint?(token)
          groups << [] of Token if complete
          complete = !token.keyword?("CONSTRAINT")
        end
        depth += 1 if token.text == "("
        depth -= 1 if token.text == ")"
        groups.last << token
      end
      # A name at the end with no constraint after it names nothing.
      unless complete || groups.size == 1
        name = groups.pop
        groups.last.concat(name)
      end
      groups
    end

    private def self.without_quotes(text : ::String) : ::String
      Grant::SQLiteEngine::SQL::Name.key(text.delete("\"'`[]"))
    end

    # Every column the entries and the condition of *index* name.
    # collar: none, .rename_index_column reaches it; sqlite_index_text_spec.cr covers it there
    private def self.references(index : Grant::SQLiteEngine::SQL::CreateIndex) : Array(Grant::SQLiteEngine::SQL::ColumnReference)
      found = index.columns.flat_map(&.expression.column_references)
      index.where.try { |where| found.concat(where.column_references) }
      found
    end

    # Where *name* starts and ends in the statement, in bytes, and the *text*
    # to put there.
    private def self.place(name : Grant::SQLiteEngine::SQL::Name, text : ::String) : {UInt32, UInt32, ::String}?
      name.start.try { |start| {start, start + name.text.bytesize, text} }
    end

    private def self.same_name?(token : Token, name : ::String) : Bool
      Grant::SQLiteEngine::SQL::Name.same?(unquote(token.text), name)
    end

    # *sql* with another text at each of *places*: a start and an end in bytes,
    # and the text.
    # collar: none, .rename_index_column reaches it; sqlite_index_text_spec.cr covers it there
    private def self.replace(sql : ::String, places : Array({UInt32, UInt32, ::String})) : ::String
      done = 0_u32
      String.build do |io|
        places.uniq.sort!.each do |start, finish, text|
          io << sql.byte_slice(done, start - done) << text
          done = finish
        end
        io << sql.byte_slice(done)
      end
    end

    # The COLLATE each column of a CREATE TABLE declares, by the
    # `SQL::Name.key` of the column. Columns that sort by BINARY, the default, are left out.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.column_collations(create_sql : ::String) : Hash(::String, ::String)
      collations = {} of ::String => ::String
      entries(create_sql).first.each do |tokens|
        next if tokens.empty?
        break if table_constraint?(tokens.first)
        depth = 0_u32
        declared = nil.as(::String?)
        tokens.each_with_index do |token, position|
          case token.text
          when "(" then depth += 1
          when ")" then depth -= 1
          else
            next unless position > 0 && depth == 0 && token.keyword?("COLLATE")
            declared = tokens[position + 1]?.try { |name| unquote(name.text) }
          end
        end
        next if declared.nil? || Grant::SQLiteEngine::SQL::Name.same?(declared, "BINARY")
        collations[Grant::SQLiteEngine::SQL::Name.key(unquote(tokens.first.text))] = declared
      end
      collations
    end

    # *name* as an index column with *collation*, the form every Grant
    # release and SQLite read alike: `"email" COLLATE NOCASE`, without
    # parentheses.
    def self.collated_column(name : ::String, collation : ::String) : ::String
      "#{quote_name(name)} COLLATE #{collation_name(collation)}"
    end

    # Words that name a column only in quotes: SQLite's reserved words, and
    # those it reads as a value.
    RESERVED = %w[ADD ALL ALTER AND AS AUTOINCREMENT BETWEEN CASE CHECK COLLATE COMMIT CONSTRAINT CREATE CURRENT_DATE CURRENT_TIME
      CURRENT_TIMESTAMP DEFAULT DEFERRABLE DELETE DISTINCT DROP ELSE ESCAPE EXCEPT EXISTS FALSE FOREIGN FROM GROUP HAVING IN INDEX
      INSERT INTERSECT INTO IS ISNULL JOIN LIMIT NOT NOTHING NOTNULL NULL ON OR ORDER PRIMARY REFERENCES RETURNING SELECT SET TABLE
      THEN TO TRANSACTION TRUE UNION UNIQUE UPDATE USING VALUES WHEN WHERE]

    # The SQL of an `add_index` column given as `email COLLATE NOCASE` or as
    # a quoted name, or nil when *text* is another expression.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.index_column(text : ::String) : ::String?
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(text)
      words = unwrap(tokens)
      name = words.first?
      return unless name && name?(name.text)
      # In parentheses, NULL, TRUE and FALSE are the value.
      return if words.size == 1 && tokens.size > 1 && value_word?(name)
      return quote_name(unquote(name.text)) if words.size == 1
      return unless collated_name?(words)
      # A misspelled name in double quotes would be a text to SQLite, so a
      # plain word stays plain, and SQLite refuses it when no column has it.
      return collated_column(unquote(name.text), unquote(words[2].text)) if name.text.byte_at(0).unsafe_chr.in?('"', '`', '[') || RESERVED.any? { |word| name.keyword?(word) }
      "#{name.text} COLLATE #{collation_name(words[2].text)}"
    end

    # collar: none, .index_column accepts a name with one collation and leaves expressions to the caller
    private def self.collated_name?(words : Array(Token)) : Bool
      words.size == 3 && words[1].keyword?("COLLATE") && (name?(words[2].text) || words[2].text.starts_with?('\''))
    end

    # Words that name a collation only in quotes: the reserved ones, INDEXED,
    # and those of a join, which may still name a column.
    RESERVED_FOR_COLLATIONS = RESERVED + %w[INDEXED CROSS FULL INNER LEFT NATURAL OUTER RIGHT]

    # *collation* as COLLATE takes it.
    # collar: none, .index_column reaches it; sqlite_index_text_spec.cr covers it there
    def self.collation_name(collation : ::String) : ::String
      name = unquote(collation)
      reserved = RESERVED_FOR_COLLATIONS.any? { |word| Grant::SQLiteEngine::SQL::Name.same?(name, word) }
      Naming.identifier?(name) && !reserved ? name : quote_name(name)
    end

    # *name* quoted whole: a dot in it is part of the name.
    def self.quote_name(name : ::String) : ::String
      "\"#{name.gsub('"', "\"\"")}\""
    end

    # Removes identifier delimiters and decodes doubled quotes.
    def self.unquote(text : ::String) : ::String
      Grant::SQLiteEngine::CreateStatement.unquote(text)
    end

    # *tokens* without the parentheses around the whole of them.
    # collar: none, .index_parts reaches it; sqlite_index_text_spec.cr covers it there
    def self.unwrap(tokens : Array(Token)) : Array(Token)
      while tokens.size > 2 && tokens.first.text == "(" && closing(tokens) == tokens.size - 1
        tokens = tokens[1...-1]
      end
      tokens
    end

    # A bare or quoted name, not a string or a number.
    # collar: none, .index_column reaches it; sqlite_index_text_spec.cr covers it there
    private def self.name?(text : ::String) : Bool
      first = text.byte_at(0)
      first.unsafe_chr.in?('"', '`', '[', '_') || first.unsafe_chr.ascii_letter? || first >= 0x80
    end

    # The position of the parenthesis that closes the first one.
    # collar: none, .index_parts reaches it; sqlite_index_text_spec.cr covers it there
    private def self.closing(tokens : Array(Token)) : UInt32?
      depth = 0_u32
      tokens.each_with_index do |token, position|
        depth += 1 if token.text == "("
        depth -= 1 if token.text == ")"
        return position.to_u32 if depth == 0 && token.text == ")"
      end
    end

    # The comma separated entries of the first parentheses of *create_sql*,
    # and the tokens after them.
    # collar: none, .index_parts reaches it; sqlite_index_text_spec.cr covers it there
    private def self.entries(create_sql : ::String) : {Array(Array(Token)), Array(Token)}
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(create_sql)
      list_of_entries = [] of Array(Token)
      open = tokens.index { |token| token.text == "(" }
      return {list_of_entries, [] of Token} unless open
      close = closing(tokens[open..]).try { |place| open + place } || tokens.size
      depth = 0_u32
      entry = [] of Token
      tokens[(open + 1)...close].each do |token|
        depth += 1 if token.text == "("
        depth -= 1 if token.text == ")"
        if depth == 0 && token.text == ","
          list_of_entries << entry
          entry = [] of Token
        else
          entry << token
        end
      end
      list_of_entries << entry
      {list_of_entries, tokens[(close + 1)..]? || [] of Token}
    end

    private def self.unreadable_index(sql : ::String) : InvalidDefinition
      InvalidDefinition.new("Cannot read the index definition #{sql.inspect}")
    end

    # Tests whether this SQLite batch needs its own rollback boundary.
    # collar: none, sqlite_schema_batch_spec.cr covers empty, single, nested and paired batches
    def self.needs_savepoint?(statements : Array(::String)) : Bool
      statements.size >= 2 && statements.none? { |sql| sql == "BEGIN" || sql.starts_with?("PRAGMA ") }
    end

    # Returns the replacement for a generated name when the indexed column changes.
    # collar: none, sqlite_index_rules_spec.cr checks generated and explicit names
    def self.default_target(index : IndexInfo, table : ::String, old : ::String, new : ::String) : ::String?
      return unless index.name == Naming.index_name(table, index.columns) && index.columns.includes?(old)
      Naming.index_name(table, index.columns.map { |column| column == old ? new : column })
    end

    # Creates the index anew from *sql*, its own text, with only the name
    # changed, and then drops the old one, so a CREATE that fails leaves it in
    # place. A name that differs only in the case of A to Z is the same name to SQLite:
    # there the DROP comes first, and `AdapterStatements#execute_together`
    # undoes it when the CREATE fails.
    # collar: none, sqlite_index_rules_spec.cr checks the order of the replacement
    def self.rename_statements(index : IndexInfo, sql : ::String, name : ::String, new_schema : ::String? = nil) : Array(::String)
      return [] of ::String if index.name == name
      attached = Naming.schema_of(index.table_name)
      schema = attached.try { |database| "#{quote_name(database)}." }
      new_schema = (new_schema || attached).try { |database| "#{quote_name(database)}." }
      create = rename_index(sql, "#{new_schema}#{quote_name(name)}")
      drop = "DROP INDEX #{schema}#{quote_name(index.name)}"
      Grant::SQLiteEngine::SQL::Name.same?(index.name, name) ? [drop, create] : [create, drop]
    end

    # *statements*, which rename the table of *index* to *new*, together with
    # those that give the index the name *name*, in the order they run. ALTER
    # TABLE has changed the kept text by then, so the new index comes from
    # *create_sql*, the text of before. An index whose WHERE names the table is
    # dropped before a legacy ALTER, which would leave the old name in it; the
    # savepoint around the statements brings it back if the CREATE fails.
    # collar: none, sqlite_index_rules_spec.cr checks the order with and without a qualified WHERE
    def self.with_index_renamed(statements : Array(::String), index : IndexInfo, create_sql : ::String, new : ::String, name : ::String) : Array(::String)
      sql, qualified = table_edit(create_sql, index.table_name.rpartition('.').last, new)
      changes = rename_statements(index, sql, name)
      return statements + changes unless qualified
      drops, rest = changes.partition(&.starts_with?("DROP INDEX "))
      drops + statements + rest
    end

    # The entries of a SQLite index as `t.index` takes them, and which of
    # them sort DESC: a plain name, a column with its collation or a name
    # that needs quotes, or an expression, to which the DSL adds the
    # parentheses. *names* are the columns of the table.
    # collar: none, Dumper#snapshot reaches it; sqlite_index_text_spec.cr covers it there
    def self.dump_columns(create_sql : ::String, names : Array(::String)) : {Array(::String), Hash(::String, ::String)}
      orders = {} of ::String => ::String
      columns = index_parts(create_sql).terms.map do |term|
        column = if name = names.find { |own| term.column?(own) }
                   if collation = term.collation
                     collated_column(name, collation)
                   else
                     Naming.identifier?(name) ? name : quote_name(name)
                   end
                 else
                   term.expression
                 end
        orders[column] = "DESC" if term.descending
        column
      end
      {columns, orders}
    end

    private def self.text_of(sql : ::String, tokens : Array(Token)) : ::String
      sql.byte_slice(tokens.first.start, tokens.last.finish - tokens.first.start)
    end
  end
end
