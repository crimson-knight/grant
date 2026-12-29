require "../../spec_helper"

# A row whose `before_save` and `after_save` run what an example gives them.
class TenantPathRecord < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table tenant_path_records

  column id : Int64, primary: true
  column label : String

  property work : Proc(TenantPathRecord, Nil)?
  property later_work : Proc(TenantPathRecord, Nil)?

  before_save :run_work
  after_save :run_later_work

  private def run_work : Nil
    work.try(&.call(self))
  end

  private def run_later_work : Nil
    later_work.try(&.call(self))
  end

  def stop : Nil
    abort!("stopped by the callback")
  end
end

class TenantPathRefused < Exception
end

private OUTER = "grant_tenant_path_outer"
private INNER = "grant_tenant_path_inner"

private def adapter : Grant::Adapter::Base
  TenantPathRecord.adapter
end

private def in_tenant(schema : String, & : -> T) : T forall T
  Grant::SchemaTenant.with(schema, adapter: adapter) { yield }
end

private def execute(sql : String) : Nil
  adapter.open(&.exec(sql))
end

private def store(label : String) : Nil
  TenantPathRecord.new(label: label).save.should be_true
end

# The labels stored in *schema*, read on a connection of its own.
private def stored(schema : String) : Array(String)
  adapter.open_pool_connection do |connection|
    connection.query_all("SELECT label FROM #{schema}.tenant_path_records ORDER BY label", as: String)
  end
end

private def row(work : Proc(TenantPathRecord, Nil)) : TenantPathRecord
  row = TenantPathRecord.new(label: "saved")
  row.work = work
  row
end

# The block that goes on is the outer one, for the server as well.
private def goes_on_in_the_outer_schema : Nil
  adapter.open(&.query_one("SELECT current_schema()", as: String)).should eq(OUTER)
  store("next")
end

# Schema tenancy is PostgreSQL only.
if {{ env("CURRENT_ADAPTER") == "pg" }}
  describe Grant::SchemaTenant do
    before_all do
      [OUTER, INNER].each do |schema|
        Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true)
        Grant::SchemaTenant.create_schema(schema, adapter: adapter)
        Grant::SchemaTenant.create_tables(schema, TenantPathRecord)
        execute("CREATE TABLE #{schema}.tenant_path_children (row_id BIGINT REFERENCES #{schema}.tenant_path_records (id) DEFERRABLE INITIALLY DEFERRED)")
      end
    end

    before_each do
      [OUTER, INNER].each { |schema| execute("TRUNCATE #{schema}.tenant_path_records, #{schema}.tenant_path_children") }
    end

    after_all do
      [OUTER, INNER].each { |schema| Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true) }
    end

    # After the save, the connection has the path of the block that uses it.
    describe "a save whose callback works for another tenant" do
      {
        "the other tenant's block sends the BEGIN"       => -> : Nil { in_tenant(INNER) { store("inner") } },
        "the other tenant's block ends before the BEGIN" => -> : Nil do
          in_tenant(INNER) { adapter.open(&.query_one("SELECT current_schema()", as: String)).should eq(INNER) }
          store("first")
        end,
        "the other tenant's block runs after the BEGIN" => -> : Nil do
          store("first")
          in_tenant(INNER) { store("inner") }
        end,
      }.each do |place, visit|
        context place do
          it "goes on in the outer schema after the save" do
            in_tenant(OUTER) do
              row(->(_record : TenantPathRecord) : Nil { visit.call }).save.should be_true
              goes_on_in_the_outer_schema
            end
            stored(OUTER).should contain("saved")
            stored(OUTER).should contain("next")
            stored(INNER).should_not contain("next")
          end

          it "goes on in the outer schema when the callback stops the save" do
            in_tenant(OUTER) do
              row(->(record : TenantPathRecord) : Nil { visit.call; record.stop }).save.should be_false
              goes_on_in_the_outer_schema
            end
            stored(OUTER).should eq(["next"])
            stored(INNER).should be_empty
          end

          it "goes on in the outer schema when the callback raises" do
            in_tenant(OUTER) do
              expect_raises(TenantPathRefused, "refused") do
                row(->(_record : TenantPathRecord) : Nil { visit.call; raise TenantPathRefused.new("refused") }).save
              end
              goes_on_in_the_outer_schema
            end
            stored(OUTER).should eq(["next"])
            stored(INNER).should be_empty
          end
        end
      end

      it "goes on in the outer schema when the server refuses the COMMIT" do
        in_tenant(OUTER) do
          saved = row(->(_record : TenantPathRecord) : Nil do
            in_tenant(INNER) do
              store("inner")
              execute("INSERT INTO tenant_path_children (row_id) VALUES (-1)")
            end
          end)
          expect_raises(Grant::InvalidForeignKey, "tenant_path_children") { saved.save }
          goes_on_in_the_outer_schema
        end
        stored(OUTER).should eq(["next"])
        stored(INNER).should be_empty
      end

      it "goes on in the outer schema when a statement of the other tenant failed" do
        in_tenant(OUTER) do
          saved = row(->(_record : TenantPathRecord) : Nil do
            in_tenant(INNER) do
              store("inner")
              execute("SELECT 1/0")
            end
          end)
          saved.save.should be_false
          goes_on_in_the_outer_schema
        end
        stored(OUTER).should eq(["next"])
        stored(INNER).should be_empty
      end

      it "goes on in the outer schema inside a transaction, which keeps its other work" do
        in_tenant(OUTER) do
          TenantPathRecord.transaction do
            store("kept")
            row(->(record : TenantPathRecord) : Nil { in_tenant(INNER) { store("inner") }; record.stop }).save.should be_false
            goes_on_in_the_outer_schema
          end
        end
        stored(OUTER).should eq(["kept", "next"])
        stored(INNER).should be_empty
      end

      it "goes on in the outer schema when `after_save` made the visit and raised" do
        in_tenant(OUTER) do
          saved = TenantPathRecord.new(label: "saved")
          saved.later_work = ->(_record : TenantPathRecord) : Nil do
            in_tenant(INNER) { store("inner") }
            raise TenantPathRefused.new("refused")
          end
          expect_raises(TenantPathRefused, "refused") { saved.save }
          goes_on_in_the_outer_schema
        end
        stored(OUTER).should eq(["next"])
        stored(INNER).should be_empty
      end

      it "goes on in the outer schema when the other tenant's block came back to it" do
        in_tenant(OUTER) do
          saved = row(->(record : TenantPathRecord) : Nil do
            in_tenant(INNER) do
              store("inner")
              in_tenant(OUTER) { store("back") }
            end
            record.stop
          end)
          saved.save.should be_false
          goes_on_in_the_outer_schema
        end
        stored(OUTER).should eq(["next"])
        stored(INNER).should be_empty
      end

      it "goes on in the outer schema when `break` left the other tenant's block" do
        in_tenant(OUTER) do
          saved = row(->(record : TenantPathRecord) : Nil do
            in_tenant(INNER) do
              store("inner")
              break
            end
            record.stop
          end)
          saved.save.should be_false
          goes_on_in_the_outer_schema
        end
        stored(OUTER).should eq(["next"])
        stored(INNER).should be_empty
      end

      it "goes on in the middle one of three blocks" do
        in_tenant(INNER) do
          in_tenant(OUTER) do
            row(->(record : TenantPathRecord) : Nil { in_tenant(INNER) { store("inner") }; record.stop }).save.should be_false
            goes_on_in_the_outer_schema
          end
          store("innermost")
        end
        stored(OUTER).should eq(["next"])
        stored(INNER).should eq(["innermost"])
      end
    end
  end
end
