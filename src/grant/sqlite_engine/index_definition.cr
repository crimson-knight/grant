module Grant::SQLiteEngine
  # The key columns of a CREATE INDEX statement (lang_createindex.html): for
  # each, the column it names (nil for an expression), the COLLATE written
  # for it (nil when none is) and whether it sorts DESC; and whether the
  # index is UNIQUE or partial (a WHERE clause). An expression term also
  # lists the names it mentions, so a write knows which columns change it.
  #
  # *read_otherwise_before*: Grant 0.27.0 through 0.32.1 read the term as an
  # expression, so a file they wrote can hold other entries (#455).
  class IndexDefinition
    record KeyTerm, column_name : String?, collation : String?, descending : Bool = false,
      list_of_mentioned_names : Array(String) = [] of String, read_otherwise_before : Bool = false

    getter list_of_key_terms : Array(KeyTerm)
    getter? unique : Bool
    getter? partial : Bool

    # The column each key term names, nil for an expression.
    def list_of_key_columns : Array(String?)
      @list_of_key_terms.map(&.column_name)
    end

    def self.parse(sql : String) : IndexDefinition
      tokens = SchemaTokenizer.tokenize(sql)
      open_at = tokens.index(&.punctuation?('('))
      raise SchemaTokenizer::Malformed.new("CREATE INDEX has no column list") unless open_at
      terms, after = split_key_terms(tokens, open_at + 1)
      unique = tokens.size > 1 && tokens[1].keyword?("UNIQUE")
      following = tokens[after]?
      new(terms, unique, !following.nil? && following.keyword?("WHERE"))
    end

    def initialize(@list_of_key_terms : Array(KeyTerm), @unique : Bool = false, @partial : Bool = false)
    end

    # Splits the tokens after the opening parenthesis at top-level commas,
    # up to the matching closing parenthesis. Returns the terms and the
    # position after that parenthesis.
    private def self.split_key_terms(tokens : Array(SchemaTokenizer::Token), start : Int32) : {Array(KeyTerm), Int32}
      terms = [] of KeyTerm
      current = [] of SchemaTokenizer::Token
      depth = 0
      index = start
      loop do
        token = tokens[index]? || raise SchemaTokenizer::Malformed.new("CREATE INDEX column list is not closed")
        index += 1
        if depth == 0 && (token.punctuation?(',') || token.punctuation?(')'))
          terms << key_column(current)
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
        return KeyTerm.new(name.text, list_of_collations.last?, descending, read_otherwise_before: name.kind.text? || collated_inside?(words))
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

    # Whether a COLLATE is left once the last one outside parentheses goes.
    private def self.collated_inside?(words : Array(SchemaTokenizer::Token)) : Bool
      words = words[0...-2] if words.size >= 3 && words[-2].keyword?("COLLATE")
      words.any?(&.keyword?("COLLATE"))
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
