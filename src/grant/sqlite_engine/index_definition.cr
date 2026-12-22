module Grant::SQLiteEngine
  # The key columns of a CREATE INDEX statement (lang_createindex.html): for
  # each, the column it names (nil for an expression), the COLLATE written
  # for it (nil when none is) and whether it sorts DESC; and whether the
  # index is UNIQUE or partial (a WHERE clause). An expression term also
  # lists the names it mentions, so a write knows which columns change it.
  #
  # *word*: the text of a term in single quotes, under the reading of an
  # earlier release, which has that word in every entry (#455).
  class IndexDefinition
    record KeyTerm, column_name : String?, collation : String?, descending : Bool = false,
      list_of_mentioned_names : Array(String) = [] of String, word : String? = nil

    getter list_of_key_terms : Array(KeyTerm)
    getter? unique : Bool
    getter? partial : Bool

    # The column each key term names, nil for an expression.
    def list_of_key_columns : Array(String?)
      @list_of_key_terms.map(&.column_name)
    end

    # collar: none, CREATE INDEX text has no bounds; index_readings_spec.cr and the CREATE INDEX specs cover its forms
    def self.parse(sql : String, reading : IndexReading = IndexReading::Current) : IndexDefinition
      tokens = SchemaTokenizer.tokenize(sql)
      open_at = tokens.index(&.punctuation?('('))
      raise SchemaTokenizer::Malformed.new("CREATE INDEX has no column list") unless open_at
      terms, after = split_key_terms(tokens, open_at + 1, reading)
      unique = tokens.size > 1 && tokens[1].keyword?("UNIQUE")
      following = tokens[after]?
      new(terms, unique, !following.nil? && following.keyword?("WHERE"))
    end

    def initialize(@list_of_key_terms : Array(KeyTerm), @unique : Bool = false, @partial : Bool = false)
    end

    # Splits the tokens after the opening parenthesis at top-level commas,
    # up to the matching closing parenthesis. Returns the terms and the
    # position after that parenthesis.
    private def self.split_key_terms(tokens : Array(SchemaTokenizer::Token), start : Int32, reading : IndexReading) : {Array(KeyTerm), Int32}
      terms = [] of KeyTerm
      current = [] of SchemaTokenizer::Token
      depth = 0
      index = start
      loop do
        token = tokens[index]? || raise SchemaTokenizer::Malformed.new("CREATE INDEX column list is not closed")
        index += 1
        if depth == 0 && (token.punctuation?(',') || token.punctuation?(')'))
          terms << (reading.current? ? key_column(current) : earlier_key_column(current))
          current = [] of SchemaTokenizer::Token
          break if token.punctuation?(')')
          next
        end
        depth += 1 if token.punctuation?('(')
        depth -= 1 if token.punctuation?(')')
        current << token
      end
      {terms, index}
    end

    # A term is a column when one name is left without its ASC/DESC, its
    # COLLATE clauses and the parentheses round it (the parser drops the
    # parentheses before sqlite3CreateIndex looks for TK_COLUMN). The name may
    # be in single quotes: sqlite3StringToId reads `'a'` and `'a' COLLATE x`
    # as the column a, and leaves a string under two COLLATEs a string.
    private def self.key_column(term : Array(SchemaTokenizer::Token)) : KeyTerm
      words = term
      last = words.last?
      descending = !last.nil? && last.keyword?("DESC")
      words = words[0...-1] if last && (descending || last.keyword?("ASC"))
      name, list_of_collations = collated_name(words)
      if name && !(name.kind.text? && list_of_collations.size > 1)
        return KeyTerm.new(name.text, list_of_collations.last?, descending)
      end
      collation = nil
      if words.size >= 2 && words[-2].keyword?("COLLATE")
        collation = words[-1].text
        words = words[0...-2]
      end
      mentioned = words.select { |word| word.kind.word? || word.kind.identifier? }.map(&.text)
      KeyTerm.new(nil, collation, descending, mentioned)
    end

    # The one name *words* hold and the collations written for it, innermost
    # first (the outermost applies); no name when *words* are an expression.
    private def self.collated_name(words : Array(SchemaTokenizer::Token)) : {SchemaTokenizer::Token?, Array(String)}
      list_of_collations = [] of String
      loop do
        if words.size == 1
          return {words.first.name? ? words.first : nil, list_of_collations}
        elsif words.size >= 3 && words.first.punctuation?('(') && words.last.punctuation?(')') && wrapped_once?(words)
          words = words[1...-1]
        elsif words.size >= 3 && words[-2].keyword?("COLLATE")
          list_of_collations.unshift(words.last.text)
          words = words[0...-2]
        else
          return {nil, list_of_collations}
        end
      end
    end

    # How Grant 0.27.0 through 0.32.1 read a term (`IndexReading::Earlier`): it
    # is a column when, after dropping ASC/DESC and a COLLATE clause,
    # one name is left. A term that C reads as a column in single quotes is
    # that word, wherever its COLLATE and its parentheses stand.
    # collar: none, .parse reaches it; index_readings_spec.cr covers it there
    private def self.earlier_key_column(term : Array(SchemaTokenizer::Token)) : KeyTerm
      words, collation, descending = strip_order_and_collation(term)
      # A parenthesized column is still a column (the parser drops the
      # parentheses before sqlite3CreateIndex looks for TK_COLUMN).
      while words.size >= 3 && words.first.punctuation?('(') && words.last.punctuation?(')') && wrapped_once?(words)
        words = words[1...-1]
      end
      only = words.first?
      named = words.size == 1 && only && (only.kind.word? || only.kind.identifier?)
      return KeyTerm.new(only.text, collation, descending) if named && only
      quoted, list_of_collations = collated_name(words)
      written = list_of_collations.size + (collation ? 1 : 0)
      word = quoted.text if quoted && quoted.kind.text? && written <= 1
      mentioned = words.select { |token| token.kind.word? || token.kind.identifier? }.map(&.text)
      KeyTerm.new(nil, collation, descending, mentioned, word)
    end

    # The term's words without a trailing ASC/DESC and COLLATE clause, with the
    # collation name and whether the term sorts descending.
    private def self.strip_order_and_collation(term : Array(SchemaTokenizer::Token)) : {Array(SchemaTokenizer::Token), String?, Bool}
      words = term.dup
      last = words.last?
      descending = !last.nil? && last.keyword?("DESC")
      words.pop if last && (last.keyword?("ASC") || last.keyword?("DESC"))
      collation = nil
      if words.size >= 2 && words[-2].keyword?("COLLATE")
        collation = words[-1].text
        words.pop(2)
      end
      {words, collation, descending}
    end

    # Whether the first token's parenthesis closes at the last token.
    private def self.wrapped_once?(words : Array(SchemaTokenizer::Token)) : Bool
      depth = 0
      words.each_with_index do |word, position|
        depth += 1 if word.punctuation?('(')
        depth -= 1 if word.punctuation?(')')
        return position == words.size - 1 if depth == 0
      end
      false
    end
  end
end
