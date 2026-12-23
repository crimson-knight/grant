require "../../spec_helper"

# Renders *fields* for a table of two columns and collects what is bound.
private def rendered(fields : Array(Grant::Query::WhereField)) : {String, Array(Grant::Columns::Type)}
  binds = [] of Grant::Columns::Type
  renderer = Grant::Query::Assembler::PredicateRenderer.new(
    "PredicateRendererProbe", "probes", ["id", "code"],
    Grant::Query::Assembler::PredicateRenderer::QuoteIdentifier.new { |column| %("#{column}") },
    Grant::Query::Assembler::PredicateRenderer::BindParameter.new { |value| binds << value; "$#{binds.size}" },
    Grant::Query::Assembler::PredicateRenderer::RecordField.new { |_| nil },
    [] of NamedTuple(type: Symbol, table: String, on: String)
  )
  {renderer.render_where_fields(fields), binds}
end

private def on_ids(operator : Symbol, ids : Array(Int64)) : Grant::Query::WhereField
  {join: :and, field: "id", operator: operator, value: ids.as(Grant::Columns::Type)}
end

describe Grant::Query::Assembler::PredicateRenderer do
  describe "#render_where_fields" do
    it "binds each value of an IN list, and a list for one array once" do
      rendered([on_ids(:in, [3_i64, 1_i64])]).should eq({"\"id\" IN ($1,$2)", [3_i64, 1_i64]})
      rendered([on_ids(:in_one_array, [3_i64, 1_i64])]).should eq({"\"id\" = ANY($1)", [[3_i64, 1_i64]]})
    end

    context "at the boundary of a list with one value" do
      it "keeps the form of the list" do
        rendered([on_ids(:in_one_array, [3_i64])]).should eq({"\"id\" = ANY($1)", [[3_i64]]})
      end
    end

    context "just past the boundary, with no value" do
      it "matches nothing and binds nothing" do
        sql, binds = rendered([on_ids(:in_one_array, [] of Int64)])
        sql.should eq("1=0")
        binds.should be_empty
      end
    end

    it "refuses a column the model does not have" do
      expect_raises(ArgumentError, %(Unknown query field "nobody" for PredicateRendererProbe)) do
        rendered([{join: :and, field: "nobody", operator: :in_one_array, value: [1_i64].as(Grant::Columns::Type)}] of Grant::Query::WhereField)
      end
    end
  end
end
