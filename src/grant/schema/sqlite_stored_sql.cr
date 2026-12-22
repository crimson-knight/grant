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
      def expression : ::String
        words = SqliteStoredSql.unwrap(tokens)
        sql.byte_slice(words.first.start - tokens.first.start, words.last.finish - words.first.start)
      end

      # True when the entry is the column *name*, with or without a COLLATE.
      # collar: none, a yes or no without bounds; sqlite_index_text_spec.cr covers both
      def column?(name : ::String) : Bool
        words = SqliteStoredSql.unwrap(tokens)
        while words.size >= 3 && words[-2].keyword?("COLLATE")
          words = SqliteStoredSql.unwrap(words[0...-2])
        end
        words.size == 1 && SqliteStoredSql.unquote(words.first.text).compare(name, case_insensitive: true) == 0
      end
    end

    # The entries of a CREATE INDEX in key order, and its WHERE condition.
    record IndexParts, terms : Array(IndexTerm), where : ::String?

    # Words that start a table constraint in place of a column's name.
    TABLE_CONSTRAINTS = %w[CONSTRAINT PRIMARY UNIQUE CHECK FOREIGN]

    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.index_parts(create_sql : ::String) : IndexParts
      list_of_entries, after = entries(create_sql)
      terms = list_of_entries.compact_map do |tokens|
        descending = tokens.last.keyword?("DESC")
        tokens = tokens[0...-1] if tokens.size > 1 && (descending || tokens.last.keyword?("ASC"))
        next if tokens.empty?
        IndexTerm.new(tokens, text_of(create_sql, tokens), descending)
      end
      where = after.first?.try(&.keyword?("WHERE")) && after.size > 1 ? text_of(create_sql, after[1..]) : nil
      IndexParts.new(terms, where)
    end

    # *create_sql* with the index's name replaced by *quoted_name*, and
    # every other byte kept.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.rename_index(create_sql : ::String, quoted_name : ::String) : ::String
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(create_sql)
      position = (tokens.index(&.keyword?("INDEX")) || raise InvalidDefinition.new("Cannot read the index definition #{create_sql.inspect}")) + 1
      position += 3 if tokens[position]?.try(&.keyword?("IF")) && tokens[position + 1]?.try(&.keyword?("NOT"))
      name = tokens[position]? || raise InvalidDefinition.new("Cannot read the index definition #{create_sql.inspect}")
      last = tokens[position + 1]?.try(&.text.==(".")) ? tokens[position + 2]? || name : name
      "#{create_sql.byte_slice(0, name.start)}#{quoted_name}#{create_sql.byte_slice(last.finish)}"
    end

    # *create_sql*, a CREATE INDEX, as it reads once the column *old* of its
    # table is named *new*. The name in a text, in a comment or as the name of
    # something else stays.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.rename_index_column(create_sql : ::String, old : ::String, new : ::String) : ::String
      index = parsed_index(create_sql, old) || return create_sql
      found = references(index).map(&.column).select(&.same?(old)).compact_map { |name| place(name) }
      # A text that is a whole entry is the column's name to SQLite.
      index_parts(create_sql).terms.each do |term|
        words = unwrap(term.tokens)
        words = unwrap(words[0...-2]) if words.size >= 3 && words[-2].keyword?("COLLATE")
        found << {words.first.start, words.first.finish} if words.size == 1 && words.first.text.starts_with?('\'') && same_name?(words.first, old)
      end
      replace(create_sql, found, quote_name(new))
    end

    # *create_sql*, a CREATE INDEX on the table *old*, as it reads once that
    # table is named *new*.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.rename_index_table(create_sql : ::String, old : ::String, new : ::String) : ::String
      tokens = Grant::SQLiteEngine::CreateStatement.tokenize(create_sql)
      open = tokens.index { |token| token.text == "(" } || return create_sql
      found = [{tokens[open - 1].start, tokens[open - 1].finish}]
      if index = parsed_index(create_sql, old)
        found.concat(references(index).compact_map(&.table).select(&.same?(old)).compact_map { |name| place(name) })
      end
      replace(create_sql, found, quote_name(new))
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

    # The parsed CREATE INDEX *create_sql*, as `.parsed` gives it for *name*.
    # collar: none, SQL text has no bounds; sqlite_column_use_spec.cr covers it through .in_index?
    def self.parsed_index(create_sql : ::String, name : ::String) : Grant::SQLiteEngine::SQL::CreateIndex?
      owner = "the index '#{Grant::SQLiteEngine::CreateStatement.index(create_sql).object_name}'"
      parsed(create_sql, name, create_sql.partition('(').last, owner).as?(Grant::SQLiteEngine::SQL::CreateIndex)
    end

    private def self.without_quotes(text : ::String) : ::String
      text.delete("\"'`[]").downcase
    end

    # Every column the entries and the condition of *index* name.
    # collar: none, .rename_index_column reaches it; sqlite_index_text_spec.cr covers it there
    private def self.references(index : Grant::SQLiteEngine::SQL::CreateIndex) : Array(Grant::SQLiteEngine::SQL::ColumnReference)
      found = index.columns.flat_map(&.expression.column_references)
      index.where.try { |where| found.concat(where.column_references) }
      found
    end

    # Where *name* starts and ends in the statement, in bytes.
    private def self.place(name : Grant::SQLiteEngine::SQL::Name) : {Int32, Int32}?
      name.start.try { |start| {start.to_i, start.to_i + name.text.bytesize} }
    end

    private def self.same_name?(token : Token, name : ::String) : Bool
      unquote(token.text).compare(name, case_insensitive: true) == 0
    end

    # *sql* with *text* at each of *places*, a start and an end in bytes.
    # collar: none, .rename_index_column reaches it; sqlite_index_text_spec.cr covers it there
    def self.replace(sql : ::String, places : Array({Int32, Int32}), text : ::String) : ::String
      done = 0
      String.build do |io|
        places.uniq.sort.each do |start, finish|
          io << sql.byte_slice(done, start - done) << text
          done = finish
        end
        io << sql.byte_slice(done)
      end
    end

    # The COLLATE each column of a CREATE TABLE declares, by the column's
    # lowercase name. Columns that sort by BINARY, the default, are left out.
    # collar: none, SQL text has no bounds; sqlite_index_text_spec.cr covers its forms
    def self.column_collations(create_sql : ::String) : Hash(::String, ::String)
      collations = {} of ::String => ::String
      entries(create_sql).first.each do |tokens|
        break if TABLE_CONSTRAINTS.any? { |word| tokens.first.keyword?(word) }
        depth = 0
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
        next if declared.nil? || declared.compare("BINARY", case_insensitive: true) == 0
        collations[unquote(tokens.first.text).downcase] = declared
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
      words = unwrap(Grant::SQLiteEngine::CreateStatement.tokenize(text))
      name = words.first?
      return unless name && name?(name.text)
      return quote_name(unquote(name.text)) if words.size == 1
      return unless words.size == 3 && words[1].keyword?("COLLATE") && (name?(words[2].text) || words[2].text.starts_with?('\''))
      # A misspelled name in double quotes would be a text to SQLite, so a
      # plain word stays plain, and SQLite refuses it when no column has it.
      return collated_column(unquote(name.text), unquote(words[2].text)) if name.text.starts_with?(/["`\[]/) || RESERVED.any? { |word| name.keyword?(word) }
      "#{name.text} COLLATE #{collation_name(words[2].text)}"
    end

    # collar: none, .index_column reaches it; sqlite_index_text_spec.cr covers it there
    def self.collation_name(collation : ::String) : ::String
      name = unquote(collation)
      Naming.identifier?(name) ? name : quote_name(name)
    end

    # *name* quoted whole: a dot in it is part of the name.
    def self.quote_name(name : ::String) : ::String
      "\"#{name.gsub('"', "\"\"")}\""
    end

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
      depth = 0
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
      depth = 0
      entry = [] of Token
      tokens[(open + 1)...close].each do |token|
        depth += 1 if token.text == "("
        depth -= 1 if token.text == ")"
        if depth == 0 && token.text == ","
          list_of_entries << entry unless entry.empty?
          entry = [] of Token
        else
          entry << token
        end
      end
      list_of_entries << entry unless entry.empty?
      {list_of_entries, tokens[(close + 1)..]? || [] of Token}
    end

    private def self.text_of(sql : ::String, tokens : Array(Token)) : ::String
      sql.byte_slice(tokens.first.start, tokens.last.finish - tokens.first.start)
    end
  end
end
