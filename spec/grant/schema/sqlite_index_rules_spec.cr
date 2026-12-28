require "../../support/schema_fixture"

# A finite search for a counterexample. Inputs describe SQL independently of
# its parser. The observations are the same plans the DSL and dumper consume.
private module SqliteIndexRules
  alias Stored = Grant::Schema::SqliteStoredSql

  record Entry, kind : Symbol, delimiters : String, column : String, collation : String,
    direction : String, generated : Bool, condition : String do
    def quoted : String
      delimiters.empty? ? column : "#{delimiters[0]}#{column}#{delimiters[1]}"
    end

    # SQL reserved words are legal as DSL input. In an expression the
    # caller supplies SQL, so a reserved operand is already delimited.
    def operand : String
      delimiters.empty? && column == "order" ? %("order") : quoted
    end

    def written : String
      case kind
      when :column
        return quoted if delimiters == "''"
        Stored.index_column(quoted + collation) || raise "column rejected: #{self}"
      when :expression
        "lower(#{operand})"
      else
        "(#{operand} || 'email')"
      end
    end

    def entry : String
      return written if kind == :column && delimiters != "''"
      written + collation
    end

    def expected_operand : String
      return quoted if delimiters == "''" && kind != :column
      %("mail")
    end

    def expected_entry : String
      case kind
      when :column     then expected_operand
      when :expression then "lower(#{expected_operand})"
      else                  "(#{expected_operand} || 'email')"
      end
    end

    def dump_violation(renamed : String) : String?
      columns, orders = Stored.dump_columns(renamed, ["mail", "kind"])
      dumped = columns.last
      return "The dump preserves descending order" unless (orders[dumped]? == "DESC") == (direction == " DESC")
      "The dump preserves the explicit collation" unless dumped.ends_with?(collation)
    end

    def violation : String?
      if kind == :column && delimiters != "''"
        plain = delimiters.empty? && column == "email" && !collation.empty?
        identifier = plain ? column : %("#{column}")
        return "Only a plain collated identifier stays bare" unless entry == identifier + collation
      end
      check_move(kind == :column)
    end

    private def check_move(simple : Bool) : String?
      suffix = simple ? "" : "_and_#{entry}"
      name = generated ? "index_t_on_#{column}#{suffix}" : "custom"
      names = simple ? [column] : [column, entry]
      index = Grant::Schema::IndexInfo.new("t", name, names)
      prefix = simple ? "" : %("#{column}", )
      quoted_name = Stored.quote_name(name)
      sql = "CREATE UNIQUE INDEX #{quoted_name} ON t(#{prefix}#{entry}#{direction})#{condition}"
      if error = table_violation(sql)
        return error
      end
      target = Stored.default_target(index, "t", column, "mail")
      replacement = "index_t_on_mail#{suffix}"
      return "Only a generated index name follows its column" unless target == (generated ? replacement : nil)
      renamed = Stored.rename_index_column(sql, column, "mail")
      new_prefix = simple ? "" : %("mail", )
      expected = "CREATE UNIQUE INDEX #{quoted_name} ON t(#{new_prefix}#{expected_entry}#{collation}#{direction})#{condition.sub(%("mail"), "'mail'")}"
      return "Renaming preserves the entry, order, collation and literal predicate" unless renamed == expected
      if error = dump_violation(renamed)
        return error
      end
      replacement_violation(index, target, renamed, expected)
    end

    private def table_violation(sql : String) : String?
      rewritten, qualified = Stored.table_edit(sql, "t", "people")
      expected = sql.sub(" ON t(", " ON \"people\"(").sub("t.kind", %("people".kind))
      return "Rename only the table and its qualifiers" unless rewritten == expected
      "A qualified predicate must leave the catalog before ALTER" unless qualified == condition.includes?("t.kind")
    end

    private def replacement_violation(index : Grant::Schema::IndexInfo, target : String?, renamed : String, expected : String) : String?
      name = index.name
      quoted_name = Stored.quote_name(name)
      changes = Stored.rename_statements(index, renamed, target || name)
      return "A custom name needs no replacement" if !generated && !changes.empty?
      if generated
        create = expected.sub(quoted_name, Stored.quote_name(target || name))
        return "Create the replacement before dropping the old index" unless changes == [create, "DROP INDEX #{quoted_name}"]
      end
      "Only a multi-statement replacement needs a savepoint" unless Stored.needs_savepoint?(changes) == generated
    end
  end

  # The complete product of the declared forms. Each move starts from the
  # input text and follows it through writing, renaming, then dumping.
  def self.each_entry(& : Entry ->) : Nil
    {:column, :expression, :concatenation}.each do |kind|
      ["", "\"\"", "[]", "``", "''"].each do |quotes|
        ["email", "order"].each do |column|
          ["", " COLLATE BINARY", " COLLATE NOCASE", " COLLATE RTRIM"].each do |collation|
            ["", " ASC", " DESC"].each do |direction|
              {false, true}.each do |generated|
                ["", %( WHERE kind <> "mail"), " WHERE kind <> 'email'", " WHERE t.kind IS NOT NULL"].each do |condition|
                  yield Entry.new(kind, quotes, column, collation, direction, generated, condition)
                end
              end
            end
          end
        end
      end
    end
  end
end

describe "SQLite index rules" do
  it "finds no counterexample in all 2880 combinations" do
    visited = 0_u16
    SqliteIndexRules.each_entry do |entry|
      if rule = entry.violation
        fail "#{rule}: #{entry}"
      end
      visited += 1
    end
    visited.should eq(2880_u16)
  end

  it "drops first for a case-only replacement and leaves a rebuild in its own transaction" do
    stored = Grant::Schema::SqliteStoredSql
    index = Grant::Schema::IndexInfo.new("t", "idx", ["x"])
    stored.rename_statements(index, "CREATE INDEX idx ON t(x)", "IDX").should eq([%(DROP INDEX "idx"), %(CREATE INDEX "IDX" ON t(x))])
    stored.needs_savepoint?(["BEGIN", "COMMIT"]).should be_false
    stored.needs_savepoint?(["PRAGMA foreign_keys = OFF", "BEGIN"]).should be_false
  end
end
