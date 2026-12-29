require "./sqlite_stored_sql"

module Grant::Schema
  # What a table rebuild does with each constraint and index of a SQLite
  # table when a column goes. C's own `ALTER TABLE ... DROP COLUMN` keeps
  # everything that does not name the column, and so does Grant. Where C
  # refuses the change, `RULES` decide.
  # :nodoc:
  module SqliteColumnUse
    # The clause a column's name can stand in.
    enum Place : UInt8
      UniqueKey
      PrimaryKey
      ForeignKey
      # The key a FOREIGN KEY of the table refers to in the table itself.
      ParentKey
      TableCheck
      # An entry or the WHERE of an index.
      Index
      # The CHECK, AS (...) and REFERENCES of another column.
      ColumnCheck
      ColumnValue
      ColumnParentKey
    end

    # What becomes of the clause.
    enum Outcome : UInt8
      Stays
      Goes
      Stops
    end

    # The rules `.outcome` follows, one for each answer.
    RULES = {
      Outcome::Stays => "What does not name the column stays as it is written",
      Outcome::Goes  => "A table constraint or index that names the column goes with it, and the log says so",
      Outcome::Stops => "A primary key, or a clause of another column, that names the column stops the change",
    }

    # One place of a table's text, and the CREATE INDEX that asks the same
    # columns: a key list is its entries, an expression is its WHERE.
    record Clause, place : Place, sql : ::String

    # What becomes of a clause at *place* that names the removed column, or does not.
    # collar: none, two finite values; sqlite_column_use_spec.cr lists every pair
    def self.outcome(place : Place, named : Bool) : Outcome
      return Outcome::Stays unless named
      case place
      in .unique_key?, .foreign_key?, .parent_key?, .table_check?, .index?
        Outcome::Goes
      in .primary_key?, .column_check?, .column_value?, .column_parent_key?
        Outcome::Stops
      end
    end

    # What becomes of *text*, a column or constraint of *table*, when the
    # column *name* goes. *owner* names the text in an error, such as `the constraint 'c'`.
    # collar: none, SQL text has no bounds; sqlite_column_use_spec.cr covers its forms
    def self.of_item(text : ::String, table : ::String, name : ::String, owner : ::String) : Outcome
      clauses(text, table).max_of? { |clause| outcome(clause.place, SqliteStoredSql.names_column?(clause.sql, name, owner)) } || Outcome::Stays
    end

    # What becomes of the index *create_sql* when the column *name* goes.
    # collar: none, SQL text has no bounds; sqlite_column_use_spec.cr covers its forms
    def self.of_index(create_sql : ::String, name : ::String) : Outcome
      outcome(:index, SqliteStoredSql.names_column?(create_sql, name, SqliteStoredSql.index_owner(create_sql)))
    end

    # The clauses of *text*, a column or constraint of *table*, that can name a column of it.
    # collar: none, .of_item reaches it; sqlite_column_use_spec.cr covers it there
    private def self.clauses(text : ::String, table : ::String) : Array(Clause)
      found = [] of Clause
      SqliteStoredSql.parentheses(text) do |tokens, inside, words|
        place = place_after(words, table, column: !SqliteStoredSql.table_constraint?(tokens.first)) || next
        sql = place.table_check? || place.column_check? || place.column_value? ? SqliteStoredSql.condition_index(inside) : SqliteStoredSql.key_index(inside)
        found << Clause.new(place, sql)
      end
      found
    end

    # The place that the parentheses after *words* are, or nil when no column
    # of *table* can stand there, as in `DECIMAL(10, 2)` or a DEFAULT.
    # collar: none, .of_item reaches it; sqlite_column_use_spec.cr covers it there
    private def self.place_after(words : Array(SqliteStoredSql::Token), table : ::String, column : Bool) : Place?
      last = words.last? || return
      before = words[-2]?
      own_key = before.try(&.keyword?("REFERENCES")) && Grant::SQLiteEngine::SQL::Name.same?(SqliteStoredSql.unquote(last.text), table)
      if column
        return Place::ColumnCheck if last.keyword?("CHECK")
        return Place::ColumnValue if last.keyword?("AS")
        return own_key ? Place::ColumnParentKey : nil
      end
      return Place::TableCheck if last.keyword?("CHECK")
      return Place::UniqueKey if last.keyword?("UNIQUE")
      return Place::PrimaryKey if before.try(&.keyword?("PRIMARY"))
      return Place::ForeignKey if before.try(&.keyword?("FOREIGN"))
      Place::ParentKey if own_key
    end
  end
end
