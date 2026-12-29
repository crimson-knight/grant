require "../../spec_helper"
require "../transaction/sql_recorder"

# A row whose callbacks run what an example gives them.
class SchemaTenantSavedRecord < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table schema_tenant_saved_records

  column id : Int64, primary: true
  column label : String

  property before : Proc(Nil)?
  property after : Proc(Nil)?

  before_save :run_before
  after_save :run_after

  private def run_before : Nil
    before.try(&.call)
  end

  private def run_after : Nil
    after.try(&.call)
  end
end

class SchemaTenantSaveRefused < Exception
end

private OUTER = "grant_tenant_save_outer"
private INNER = "grant_tenant_save_inner"

private def adapter : Grant::Adapter::Base
  SchemaTenantSavedRecord.adapter
end

private def in_tenant(schema : String = OUTER, & : -> T) : T forall T
  Grant::SchemaTenant.with(schema, adapter: adapter) { yield }
end

# The labels stored in *schema*, read on a connection of its own.
private def stored(schema : String = OUTER) : Array(String)
  adapter.open_pool_connection do |connection|
    connection.query_all("SELECT label FROM #{schema}.schema_tenant_saved_records ORDER BY label", as: String)
  end
end

private def row(label : String, before : Proc(Nil)? = nil, after : Proc(Nil)? = nil) : SchemaTenantSavedRecord
  row = SchemaTenantSavedRecord.new(label: label)
  row.before = before
  row.after = after
  row
end

private def refuse : Proc(Nil)
  -> : Nil { raise SchemaTenantSaveRefused.new("refused by the callback") }
end

private def insert_sql(label : String) : String
  "INSERT INTO schema_tenant_saved_records (label) VALUES ('#{label}')"
end

private def current_schema : String
  adapter.open(&.query_one("SELECT current_schema()", as: String))
end

# Schema tenancy is PostgreSQL only.
if {{ env("CURRENT_ADAPTER") == "pg" }}
  describe Grant::SchemaTenant do
    before_all do
      [OUTER, INNER].each do |schema|
        Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true)
        Grant::SchemaTenant.create_schema(schema, adapter: adapter)
        Grant::SchemaTenant.create_tables(schema, SchemaTenantSavedRecord)
      end
    end

    before_each do
      [OUTER, INNER].each { |schema| in_tenant(schema) { SchemaTenantSavedRecord.clear } }
    end

    after_all do
      [OUTER, INNER].each { |schema| Grant::SchemaTenant.drop_schema(schema, adapter: adapter, cascade: true) }
    end

    describe ".current_connection?" do
      it "gives the connection of the block" do
        in_tenant do
          Grant::SchemaTenant.current_connection?(adapter).should be(adapter.with_connection(&.itself))
        end
      end

      context "at the boundary: the last statement of the block" do
        it "still gives the connection" do
          in_tenant { Grant::SchemaTenant.current_connection?(adapter).should_not be_nil }
        end
      end

      context "just past the boundary: after the block" do
        it "gives nil, and a tenant's table is not found" do
          in_tenant { }
          Grant::SchemaTenant.current_connection?(adapter).should be_nil
          expect_raises(Grant::StatementInvalid, "schema_tenant_saved_records") do
            adapter.open(sql: insert_sql("lost"), binds: [] of Grant::Columns::Type, &.exec(insert_sql("lost")))
          end
        end
      end
    end

    describe "a save in the block" do
      it "takes back a new row when a callback raises" do
        in_tenant do
          expect_raises(SchemaTenantSaveRefused, "refused by the callback") { row("new", after: refuse).save }
          SchemaTenantSavedRecord.count.should eq(0)
        end
        stored.should be_empty
      end

      it "takes back a changed row when a callback raises" do
        in_tenant do
          saved = row("before")
          saved.save.should be_true
          saved.after = refuse
          saved.label = "after"
          expect_raises(SchemaTenantSaveRefused, "refused by the callback") { saved.save }
        end
        stored.should eq(["before"])
      end

      it "takes back the row when a callback ends the save with Rollback" do
        in_tenant do
          row("new", after: -> : Nil { raise Grant::Transaction::Rollback.new }).save
        end
        stored.should be_empty
      end

      it "takes back a row that a callback saved" do
        in_tenant do
          other = -> : Nil do
            row("child").save.should be_true
            raise SchemaTenantSaveRefused.new("refused after the child")
          end
          expect_raises(SchemaTenantSaveRefused, "refused after the child") { row("parent", after: other).save }
        end
        stored.should be_empty
      end

      it "takes back what a callback wrote before the row, on every way to the connection" do
        ways = {
          "Adapter#open"            => -> : Nil { adapter.open(&.exec(insert_sql("raw"))) },
          "Adapter#with_connection" => -> : Nil { adapter.with_connection(&.exec(insert_sql("raw"))) },
          ".current_connection?"    => -> : Nil do
            connection = Grant::SchemaTenant.current_connection?(adapter) || raise "no tenant connection"
            connection.exec(insert_sql("raw"))
          end,
        }
        ways.each do |way, write|
          in_tenant do
            expect_raises(SchemaTenantSaveRefused, "refused by the callback") do
              row("new", before: write, after: refuse).save
            end
          end
          {way, stored}.should eq({way, [] of String})
        end
      end

      it "takes back only the refused save" do
        in_tenant do
          row("first").save.should be_true
          expect_raises(SchemaTenantSaveRefused, "refused by the callback") { row("second", after: refuse).save }
          row("third").save.should be_true
        end
        stored.should eq(["first", "third"])
      end

      it "takes back a refused save in a tenant's block inside a transaction, and keeps the rest" do
        SchemaTenantSavedRecord.transaction do
          in_tenant do
            row("first").save.should be_true
            expect_raises(SchemaTenantSaveRefused, "refused by the callback") { row("second", after: refuse).save }
          end
        end
        stored.should eq(["first"])
      end

      it "stores the row before its save returns" do
        in_tenant do
          row("kept").save.should be_true
          stored.should eq(["kept"])
        end
      end

      it "sends one BEGIN and one COMMIT for a save, and nothing for a save without changes" do
        in_tenant do
          saved = row("kept")
          TransactionSqlRecorder.record { saved.save.should be_true }.should eq(["BEGIN READ WRITE", "COMMIT"])
          TransactionSqlRecorder.record { saved.save.should be_true }.should be_empty
        end
      end
    end

    describe ".with" do
      it "takes back both tenants' rows when a save's callback switched and raised" do
        in_tenant do
          switched = -> : Nil do
            in_tenant(INNER) { SchemaTenantSavedRecord.create!(label: "inner") }
            raise SchemaTenantSaveRefused.new("refused after the switch")
          end
          expect_raises(SchemaTenantSaveRefused, "refused after the switch") do
            row("outer", before: switched).save
          end
        end
        stored(INNER).should be_empty
        stored.should be_empty
      end

      it "stores both tenants' rows when a save's callback switches" do
        in_tenant do
          switched = -> : Nil { in_tenant(INNER) { SchemaTenantSavedRecord.create!(label: "inner") } }
          row("outer", before: switched).save.should be_true
          current_schema.should eq(OUTER)
        end
        stored(INNER).should eq(["inner"])
        stored.should eq(["outer"])
      end

      context "at the boundary: the last statement of a nested switch in a transaction is accepted" do
        it "restores the outer schema inside the transaction" do
          in_tenant do
            SchemaTenantSavedRecord.transaction do
              in_tenant(INNER) { SchemaTenantSavedRecord.create!(label: "inner") }
              current_schema.should eq(OUTER)
            end
          end
          stored(INNER).should eq(["inner"])
        end
      end

      context "just past the boundary: that statement is refused" do
        it "gives the statement's error, and the outer block goes on after the ROLLBACK" do
          in_tenant do
            expect_raises(Grant::StatementInvalid, "no_such_table") do
              SchemaTenantSavedRecord.transaction do
                in_tenant(INNER) { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
              end
            end
            current_schema.should eq(OUTER)
            row("next").save.should be_true
          end
          stored.should eq(["next"])
          stored(INNER).should be_empty
        end

        it "keeps the outer block in use when the save's callback made that statement" do
          in_tenant do
            failing = -> : Nil do
              in_tenant(INNER) { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
            end
            refused = row("outer", before: failing)
            refused.save.should be_false
            refused.errors.map(&.message.to_s).join.should contain("no_such_table")
            current_schema.should eq(OUTER)
            row("next").save.should be_true
          end
          stored.should eq(["next"])
        end

        it "goes on in the outer schema without a transaction around the switch" do
          in_tenant do
            expect_raises(Grant::StatementInvalid, "no_such_table") do
              in_tenant(INNER) { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
            end
            current_schema.should eq(OUTER)
            row("next").save.should be_true
          end
          stored.should eq(["next"])
          stored(INNER).should be_empty
        end

        it "goes on in the outer schema when a transaction began and ended in the switch" do
          in_tenant do
            expect_raises(Grant::StatementInvalid, "no_such_table") do
              in_tenant(INNER) do
                SchemaTenantSavedRecord.transaction { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
              end
            end
            current_schema.should eq(OUTER)
            row("next").save.should be_true
          end
          stored.should eq(["next"])
          stored(INNER).should be_empty
        end

        it "goes on in the outer schema when that transaction's block rescued the statement" do
          in_tenant do
            expect_raises(Grant::Transaction::AbortedError) do
              in_tenant(INNER) do
                SchemaTenantSavedRecord.transaction do
                  expect_raises(Grant::StatementInvalid, "no_such_table") { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
                end
              end
            end
            current_schema.should eq(OUTER)
            row("next").save.should be_true
          end
          stored.should eq(["next"])
          stored(INNER).should be_empty
        end

        it "goes on in the outer schema after a savepoint around the switch" do
          in_tenant do
            SchemaTenantSavedRecord.transaction do
              expect_raises(Grant::StatementInvalid, "no_such_table") do
                SchemaTenantSavedRecord.transaction(requires_new: true) do
                  in_tenant(INNER) { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
                end
              end
              current_schema.should eq(OUTER)
              row("next").save.should be_true
            end
          end
          stored.should eq(["next"])
        end

        it "still raises when a transaction opened in the nested switch is left open after that statement" do
          in_tenant do
            handle = nil.as(Grant::Transaction::Handle?)
            expect_raises(Grant::PQ::PQError, "current transaction is aborted") do
              in_tenant(INNER) do
                handle = Grant.connection("pg").begin_transaction
                expect_raises(Grant::StatementInvalid, "no_such_table") { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
              end
            end
            (handle || raise "no transaction").rollback
          end
          stored.should be_empty
        end

        it "still raises when that transaction is a savepoint" do
          in_tenant do
            SchemaTenantSavedRecord.transaction do
              handle = nil.as(Grant::Transaction::Handle?)
              expect_raises(Grant::PQ::PQError, "current transaction is aborted") do
                in_tenant(INNER) do
                  handle = Grant.connection("pg").begin_transaction
                  expect_raises(Grant::StatementInvalid, "no_such_table") { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
                end
              end
              (handle || raise "no savepoint").rollback
            end
          end
          stored.should be_empty
        end

        it "raises the reset error when the connection is gone" do
          expect_raises(Grant::SchemaTenantResetError, "Could not restore PostgreSQL search_path for schema '#{OUTER}'") do
            in_tenant do
              in_tenant(INNER) { Grant::SchemaTenant.current_connection?(adapter).try(&.close) }
            end
          end
        end

        it "raises the reset error at once when the connection is gone after such a statement in a transaction" do
          expect_raises(Grant::Transaction::AbortedError, "The transaction was rolled back: a statement in it failed") do
            in_tenant do
              SchemaTenantSavedRecord.transaction do
                expect_raises(Grant::SchemaTenantResetError, "Could not restore PostgreSQL search_path for schema '#{OUTER}'") do
                  in_tenant(INNER) do
                    expect_raises(Grant::StatementInvalid, "no_such_table") { SchemaTenantSavedRecord.exec("INSERT INTO no_such_table VALUES (1)") }
                    Grant::SchemaTenant.current_connection?(adapter).try(&.close)
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
