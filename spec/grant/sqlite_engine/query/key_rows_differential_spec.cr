require "spec"
require "../../../support/sqlite_engine/reference_library"
require "../../../support/sqlite_engine/query_oracle"

# tuple_row_value_sql binds one pair per key. Only the columns and indexes
# declare collations. Compare the rows after each write as well as the read.
private alias KeyEngine = Grant::SQLiteEngine

private def check_key_rows(table : String, index : String, condition : String, bindings : Array(KeyEngine::Value)) : Nil
  pager = KeyEngine::Pager.open_read_write(KeyEngine::MemoryFileSystem.new, ":memory:")
  database = KeyEngine::Database.new(pager)
  begin
    reference = SQLiteQueryOracle::Connection.new(":memory:")
    session = KeyEngine::Query::Session.new(database)
    insert_rows = "INSERT INTO t VALUES ('x','a',1), ('x','A',2), ('X','a',3), ('y','A',4), ('x','b ',5), ('x','b',6), ('x',NULL,7)"
    stored = "SELECT * FROM t ORDER BY n"
    [table, index, insert_rows, "SELECT * FROM t WHERE #{condition} ORDER BY n",
     "UPDATE t SET n = n + 10 WHERE #{condition}", stored,
     "DELETE FROM t WHERE tenant = 'x' AND #{condition}", stored].each do |sql|
      next if sql.empty?
      parameters = sql.includes?('?') ? bindings : [] of KeyEngine::Value
      expected = reference.query(sql, parameters)
      actual = SQLiteQueryOracle.engine_query(session, sql, parameters)
      expected.error.should be_nil, "#{sql}: #{expected.error}"
      actual.error.should be_nil, "#{sql}: #{actual.error}"
      actual.list_of_rows.should eq(expected.list_of_rows), "#{table} #{index} #{condition} #{bindings} at #{sql}"
    end
  ensure
    reference.try &.close
    database.close
  end
end

describe "SQLite membership with bound composite keys" do
  collations = ["", " COLLATE NOCASE", " COLLATE RTRIM", " COLLATE BINARY"]
  indexes = ["", "CREATE INDEX i ON t(k)", "CREATE INDEX i ON t(tenant, k)", "CREATE UNIQUE INDEX i ON t(tenant, k, n)",
             "CREATE INDEX i ON t(k COLLATE NOCASE, tenant)", "PRIMARY KEY"]
  pairs = [["x", "a", "x", "zz"] of KeyEngine::Value, ["x", "zz", "x", "a"] of KeyEngine::Value,
           ["X", "A", "x", "b"] of KeyEngine::Value, ["x", "a", "y", "A", "x", "b "] of KeyEngine::Value,
           ["x", "a"] of KeyEngine::Value, ["x", "a", "x", nil] of KeyEngine::Value]
  collations.each do |tenant|
    collations.each do |key|
      description = "matches C for tenant#{tenant} and k#{key} across 72 scripts"
      unless SQLiteEngineReferenceLibrary.linked?
        pending SQLiteEngineReferenceLibrary.pending_reason(description)
        next
      end
      it description do
        scripts = 0_u8
        indexes.each do |index|
          primary = index == "PRIMARY KEY"
          table = "CREATE TABLE t(tenant TEXT#{tenant}, k TEXT#{key}, n#{primary ? ", PRIMARY KEY (tenant, k, n)" : ""})"
          pairs.each do |bindings|
            rows = Array.new(bindings.size // 2, "(?, ?)").join(", ")
            ["IN", "NOT IN"].each do |operator|
              check_key_rows(table, primary ? "" : index, "(tenant, k) #{operator} (VALUES #{rows})", bindings)
              scripts += 1_u8
            end
          end
        end
        scripts.should eq(72_u8)
      end
    end
  end
end
