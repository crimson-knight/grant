require "../../support/schema_fixture"

# A finite search for a counterexample. Inputs describe SQL independently of
# its parser. The observations are the same plans the DSL and dumper consume.
private module SqliteIndexRules
  alias Stored = Grant::Schema::SqliteStoredSql

  def self.quote_identifier(name : String) : String
    %("#{name.gsub('"', "\"\"")}")
  end

  record Entry, kind : Symbol, delimiters : String, column : String, collation : String,
    direction : String, generated : Bool, condition : String do
    def quoted : String
      delimiters.empty? ? column : "#{delimiters[0]}#{column}#{delimiters[1]}"
    end

    # SQLite takes the outermost of two COLLATE operators, and reads a text
    # as the column's name through one of them only.
    def chained? : Bool
      collation.split(" COLLATE ").size > 2
    end

    # SQL reserved words are legal as DSL input. In an expression the
    # caller supplies SQL, so a reserved operand is already delimited.
    def operand : String
      delimiters.empty? && column == "order" ? %("order") : quoted
    end

    def expected_written : String
      case kind
      when :column
        return operand + collation if delimiters == "''" || chained?
        plain = delimiters.empty? && column == "email" && !collation.empty?
        identifier = plain ? column : %("#{column}")
        identifier + collation
      when :expression
        "lower(#{operand})#{collation}"
      else
        "(#{operand} || 'email')#{collation}"
      end
    end

    def expected_operand : String
      return quoted if delimiters == "''" && (kind != :column || chained?)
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
      collated = if chained? && kind == :column && delimiters != "''"
                   dumped == %("mail" COLLATE NOCASE)
                 else
                   dumped.ends_with?(collation) && (!collation.empty? || !dumped.includes?(" COLLATE "))
                 end
      "The dump preserves the explicit collation" unless collated
    end

    def violation : String?
      simple = kind == :column && !chained?
      if simple && delimiters != "''"
        return "Only a plain collated identifier stays bare" unless Stored.index_column(quoted + collation) == expected_written
      else
        return "Only a plain collated identifier stays bare" unless Stored.index_column(expected_written).nil?
      end
      check_move(simple)
    end

    private def check_move(simple : Bool) : String?
      entry = expected_written
      suffix = simple ? "" : "_and_#{entry}"
      name = generated ? "index_t_on_#{column}#{suffix}" : "custom"
      names = simple ? [column] : [column, entry]
      index = Grant::Schema::IndexInfo.new("t", name, names)
      prefix = simple ? "" : %("#{column}", )
      quoted_name = SqliteIndexRules.quote_identifier(name)
      sql = "CREATE UNIQUE INDEX #{quoted_name} ON t(#{prefix}#{entry}#{direction})#{condition}"
      if error = table_violation(index, sql)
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

    # Renames the table t to people and the index to moved.
    private def table_violation(index : Grant::Schema::IndexInfo, sql : String) : String?
      quoted_name = SqliteIndexRules.quote_identifier(index.name)
      alter = "ALTER TABLE t RENAME TO people"
      drop = "DROP INDEX #{quoted_name}"
      create = sql.sub(" ON t(", " ON \"people\"(").sub("t.kind", %("people".kind)).sub(quoted_name, %("moved"))
      order = Stored.with_index_renamed([alter], index, sql, "people", "moved")
      return "Rename only the table and its qualifiers" unless order.includes?(create)
      return "Every statement runs once" unless order.sort == [alter, create, drop].sort
      return "The new index waits for the table's new name" unless order.index!(create) > order.index!(alter)
      "A qualified predicate must leave the catalog before ALTER" unless (order.index!(drop) < order.index!(alter)) == condition.includes?("t.kind")
    end

    private def replacement_violation(index : Grant::Schema::IndexInfo, target : String?, renamed : String, expected : String) : String?
      name = index.name
      quoted_name = SqliteIndexRules.quote_identifier(name)
      changes = Stored.rename_statements(index, renamed, target || name)
      return "A custom name needs no replacement" if !generated && !changes.empty?
      if generated
        create = expected.sub(quoted_name, SqliteIndexRules.quote_identifier(target || name))
        return "Create the replacement before dropping the old index" unless changes == [create, "DROP INDEX #{quoted_name}"]
      end
      return "Only a multi-statement replacement needs a savepoint" unless Stored.needs_savepoint?(changes) == generated && !Stored.needs_savepoint?([expected])
    end
  end

  # The complete product of the declared forms. Each move starts from the
  # input text and follows it through writing, renaming, then dumping.
  def self.each_entry(& : Entry ->) : Nil
    {:column, :expression, :concatenation}.each do |kind|
      ["", "\"\"", "[]", "``", "''"].each do |quotes|
        ["email", "order"].each do |column|
          ["", " COLLATE BINARY", " COLLATE NOCASE", " COLLATE RTRIM", " COLLATE BINARY COLLATE NOCASE"].each do |collation|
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
  it "finds no counterexample in all 3600 combinations" do
    visited = 0_u16
    SqliteIndexRules.each_entry do |entry|
      if rule = entry.violation
        fail "#{rule}: #{entry}"
      end
      visited += 1
    end
    visited.should eq(3600_u16)
  end

  it "drops every index with a qualified WHERE before the table gets its new name" do
    stored = Grant::Schema::SqliteStoredSql
    statements = ["ALTER"]
    {"a" => " WHERE t.x > 0", "b" => "", "c" => " WHERE t.y > 0"}.each do |name, condition|
      index = Grant::Schema::IndexInfo.new("main.t", name, ["x"])
      statements = stored.with_index_renamed(statements, index, "CREATE INDEX #{name} ON t(x)#{condition}", "p", "#{name}2")
    end
    statements.should eq([%(DROP INDEX "main"."c"), %(DROP INDEX "main"."a"), "ALTER",
                          %(CREATE INDEX "main"."a2" ON "p"(x) WHERE "p".x > 0),
                          %(CREATE INDEX "main"."b2" ON "p"(x)), %(DROP INDEX "main"."b"),
                          %(CREATE INDEX "main"."c2" ON "p"(x) WHERE "p".y > 0)])
  end

  it "drops first for a case-only replacement and leaves a rebuild in its own transaction" do
    stored = Grant::Schema::SqliteStoredSql
    index = Grant::Schema::IndexInfo.new("t", "idx", ["x"])
    stored.rename_statements(index, "CREATE INDEX idx ON t(x)", "IDX").should eq([%(DROP INDEX "idx"), %(CREATE INDEX "IDX" ON t(x))])
    stored.needs_savepoint?(["BEGIN", "COMMIT"]).should be_false
    stored.needs_savepoint?(["PRAGMA foreign_keys = OFF", "BEGIN"]).should be_false
  end
end
