require "../../strict_annotations"

module Grant::Query::Assembler
  class Sqlite(Model) < Base(Model)
    @placeholder = "?"

    @[TypeOnce]
    def add_parameter(value : Grant::Columns::Type) : String
      @numbered_parameters << value
      "?"
    end

    protected def double_cast_sql(expression : String) : String
      "CAST(#{expression} AS REAL)"
    end

    # SQLite compares the text of a decimal character by character, so "9.5"
    # comes after "100.5". A key that starts with the place of the point, always
    # three digits, compares the amounts: "102" + "9.5" and "104" + "100.5".
    # Below zero the longer amount is the smaller one.
    @[Override]
    @[TypeOnce]
    # collar: none, #aggregate_expression calls it; decimal_pluck_spec.cr covers amounts of any length and sign
    protected def decimal_text_extremum_sql(function : String, column : String) : String
      key = "(100 + instr(#{column} || '.', '.')) || #{column}"
      below_zero = "CASE WHEN #{column} LIKE '-%' THEN #{key} END"
      from_zero = "CASE WHEN #{column} NOT LIKE '-%' THEN #{key} END"
      first, second = function == "MIN" ? {"MAX(#{below_zero})", "MIN(#{from_zero})"} : {"MAX(#{from_zero})", "MIN(#{below_zero})"}
      "COALESCE(substr(#{first}, 4), substr(#{second}, 4))"
    end

    # SQLite exposes the human-readable plan via `EXPLAIN QUERY PLAN`. The bare
    # `EXPLAIN` form emits VDBE bytecode, which is rarely useful; SQLite has no
    # PG-style `ANALYZE`, so the keyword is the same regardless of *analyze*.
    def explain_keyword(analyze : Bool = false) : String
      "EXPLAIN QUERY PLAN"
    end

    # Generate SQL for pluck operation
    def pluck_sql(fields : Array(String)) : String
      select_fields = fields.map do |field|
        sql_field = pluck_field_sql(field)
        add_aggregate_field(sql_field)
        sql_field
      end.join(", ")

      build_sql do |s|
        s << with_clause
        s << "#{select_keyword} #{select_fields}"
        s << from_clause
        s << joins
        s << where
        s << group_by
        s << having
        s << order
        s << limit
        s << offset
      end
    end
  end
end
