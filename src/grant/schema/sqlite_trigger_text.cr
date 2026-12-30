module Grant::Schema
  # :nodoc:
  #
  # Reads the `CREATE TRIGGER` and `CREATE VIEW` texts that SQLite keeps in
  # `sqlite_schema`. SQLite writes them from the name on as the author wrote
  # them, after a plain `CREATE TRIGGER` or `CREATE VIEW`: `TEMP`, `IF NOT
  # EXISTS` and the schema before the name are left out.
  module SqliteTriggerText
    # Comments, strings, quoted names, words and, for the rest, single
    # characters. As in SQLite every character outside ASCII belongs to a word.
    TOKEN = /--[^\n]*|\/\*(?:[^*]|\*+[^*\/])*\*+\/|'[^']*(?:''[^']*)*'|"[^"]*(?:""[^"]*)*"|`[^`]*(?:``[^`]*)*`|\[[^\]]*\]|[^\x00-\x23\x25-\x2F\x3A-\x40\x5B-\x5E\x60\x7B-\x7F]+|[\s\S]/

    # What a trigger waits for.
    enum Event : UInt8
      Insert
      Update
      Delete
    end

    # The part of a trigger before its body: the event, the columns after
    # `UPDATE OF`, and the schema, when it is written, and the table after
    # `ON`. All names are as they are written, with their quotes.
    record Header, event : Event, update_columns : Array(::String), schema : ::String?, table : ::String

    # All tokens of *sql*, white space and comments too, so that joining them
    # gives *sql* again.
    def self.tokens(sql : ::String) : Array(::String)
      sql.scan(TOKEN).map(&.[0])
    end

    # The header of the trigger text *sql*, or nil when it cannot be read.
    # collar: none, SqliteRebuildCheck alone calls it; sqlite_trigger_text_spec.cr covers it
    def self.header(sql : ::String) : Header?
      words = tokens(sql).reject { |token| token.blank? || token.starts_with?("--") || token.starts_with?("/*") }
      # CREATE TRIGGER name, and then BEFORE, AFTER or INSTEAD OF.
      start = words.index(3) { |word| Event.parse?(word) } || return
      event = Event.parse?(words[start]) || return
      on = words.index(start) { |word| word.compare("ON", case_insensitive: true) == 0 } || return
      name = words[on + 1]? || return
      table = words[on + 3]? if words[on + 2]? == "."
      # UPDATE OF a, b: the names between OF and ON.
      columns = on > start + 1 ? words[(start + 2)...on].reject(",") : [] of ::String
      table ? Header.new(event, columns, name, table) : Header.new(event, columns, nil, name)
    end

    # *sql* with its trigger or view created in *schema*. SQLite keeps the same
    # text for it as before.
    # collar: none, it writes a name into a text; sqlite_trigger_text_spec.cr covers it
    def self.create_in(sql : ::String, schema : ::String) : ::String
      sql.sub(/\ACREATE\s+(TRIGGER|VIEW)\s+/i) do |_, match|
        temp?(schema) ? "CREATE TEMP #{match[1]} " : "CREATE #{match[1]} #{quote(schema)}."
      end
    end

    # The names of *columns* that *sql* writes in double quotes. SQLite reads
    # such a name as text once the column is gone, without an error.
    # collar: none, SqliteRebuildCheck alone calls it; sqlite_trigger_text_spec.cr covers it
    def self.double_quoted(sql : ::String, columns : Array(::String)) : Array(::String)
      return [] of ::String if columns.empty?
      tokens(sql).compact_map { |token| unquote(token) if token.starts_with?('"') && among?(columns, unquote(token)) }.uniq!
    end

    # *sql* with every double-quoted name of *columns* in backquotes, which
    # SQLite reads as a name only.
    # collar: none, SqliteRebuildCheck alone calls it; sqlite_trigger_text_spec.cr covers it
    def self.with_strict_names(sql : ::String, columns : Array(::String)) : ::String
      tokens(sql).join do |token|
        next token unless token.starts_with?('"') && among?(columns, unquote(token))
        "`#{unquote(token).gsub('`', "``")}`"
      end
    end

    # *name* as one quoted name, dots included.
    def self.quote(name : ::String) : ::String
      %("#{name.gsub('"', "\"\"")}")
    end

    # Returns true when *schema* is `temp`, in any letter case.
    def self.temp?(schema : ::String) : Bool
      schema.compare("temp", case_insensitive: true) == 0
    end

    # SQLite compares names without the case of A to Z only.
    def self.among?(columns : Array(::String), name : ::String) : Bool
      columns.any? { |column| column.downcase(Unicode::CaseOptions::ASCII) == name.downcase(Unicode::CaseOptions::ASCII) }
    end

    # The name that *token* writes, with or without quotes of any kind.
    # collar: none, SqliteRebuildCheck alone calls it; sqlite_trigger_text_spec.cr covers it
    def self.unquote(token : ::String) : ::String
      case token[0]?
      when '"', '`', '\'' then token[1...-1].gsub(token[0].to_s * 2, token[0])
      when '['            then token[1...-1]
      else                     token
      end
    end
  end
end
