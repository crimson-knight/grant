require "../../spec_helper"

# Renders *fields* for a table of two columns and collects what is bound.
# *one_array* is the list to bind as one array.
private def rendered(fields : Array(Grant::Query::WhereField), one_array : Grant::Query::OneArray? = nil) : {String, Array(Grant::Columns::Type)}
  binds = [] of Grant::Columns::Type
  renderer = Grant::Query::Assembler::PredicateRenderer.new(
    "PredicateRendererProbe", "probes", ["id", "code"],
    Grant::Query::Assembler::PredicateRenderer::QuoteIdentifier.new { |column| %("#{column}") },
    Grant::Query::Assembler::PredicateRenderer::BindParameter.new { |value| binds << value; "$#{binds.size}" },
    Grant::Query::Assembler::PredicateRenderer::RecordField.new { |_| nil },
    [] of NamedTuple(type: Symbol, table: String, on: String)
  )
  renderer.one_array = one_array
  {renderer.render_where_fields(fields), binds}
end

private def on_ids(operator : Symbol, ids : Array(Int64)) : Grant::Query::WhereField
  {join: :and, field: "id", operator: operator, value: ids.as(Grant::Columns::Type)}
end

describe Grant::Query::Assembler::PredicateRenderer do
  describe "#render_where_fields" do
    it "binds each value of an IN list, and the list chosen for one array once" do
      ids = [3_i64, 1_i64]
      rendered([on_ids(:in, ids)]).should eq({"\"id\" IN ($1,$2)", [3_i64, 1_i64]})
      rendered([on_ids(:in, ids)], one_array: ids).should eq({"\"id\" = ANY($1)", [[3_i64, 1_i64]]})
    end

    it "binds each value of every other list beside it: an equal one, and the same one under NOT IN" do
      ids = [3_i64, 1_i64]
      sql, binds = rendered([on_ids(:in, ids.dup), on_ids(:nin, ids), on_ids(:in, ids)], one_array: ids)
      sql.should eq("\"id\" IN ($1,$2) AND \"id\" NOT IN ($3,$4) AND \"id\" = ANY($5)")
      binds.should eq([3_i64, 1_i64, 3_i64, 1_i64, [3_i64, 1_i64]])
    end

    it "gives no operator the form of one array, whatever its name" do
      ids = [3_i64, 1_i64]
      rendered([on_ids(:in_one_array, ids)]).should eq({"\"id\" in_one_array ($1,$2)", [3_i64, 1_i64]})
      rendered([on_ids(:in_one_array, ids)], one_array: ids).should eq({"\"id\" in_one_array ($1,$2)", [3_i64, 1_i64]})
    end

    context "at the boundary of a list with one value" do
      it "keeps the form of the list" do
        ids = [3_i64]
        rendered([on_ids(:in, ids)], one_array: ids).should eq({"\"id\" = ANY($1)", [[3_i64]]})
      end
    end

    context "just past the boundary, with no value" do
      it "matches nothing and binds nothing" do
        ids = [] of Int64
        sql, binds = rendered([on_ids(:in, ids)], one_array: ids)
        sql.should eq("1=0")
        binds.should be_empty
      end
    end

    it "refuses a column the model does not have" do
      ids = [1_i64]
      expect_raises(ArgumentError, %(Unknown query field "nobody" for PredicateRendererProbe)) do
        rendered([{join: :and, field: "nobody", operator: :in, value: ids.as(Grant::Columns::Type)}] of Grant::Query::WhereField, one_array: ids)
      end
    end
  end
end
