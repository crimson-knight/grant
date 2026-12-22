require "../spec_helper"

# Adapters built from a URL nobody connects to: splitting is arithmetic.
private def pg_adapter : Grant::Adapter::Pg
  Grant::Adapter::Pg.new(name: "bulk_limits_pg", url: "postgres://localhost/bulk_limits")
end

private def mysql_adapter : Grant::Adapter::Mysql
  Grant::Adapter::Mysql.new(name: "bulk_limits_mysql", url: "mysql://localhost/bulk_limits")
end

private def placeholder_count(sql : String, placeholder : Char) : Int32
  sql.count(placeholder)
end

private NO_CONFLICT = Grant::Bulk::Conflict.new(Grant::Bulk::Conflict::Mode::Raise)

describe "bulk write splitting on PostgreSQL and MySQL" do
  {"PostgreSQL" => pg_adapter, "MySQL" => mysql_adapter}.each do |server, adapter|
    describe server do
      it "binds up to 65,535 parameters in one statement" do
        adapter.bulk_bind_limit.should eq(65_535)
      end

      context "at the boundary: columns in one row" do
        it "fits 65,535 one-column rows and one 65,535-column row" do
          adapter.bulk_chunk_rows(1).should eq(65_535)
          adapter.bulk_chunk_rows(65_535).should eq(1)
        end

        it "rounds down where the columns do not divide the cap" do
          adapter.bulk_chunk_rows(2).should eq(32_767)
          adapter.bulk_chunk_rows(32_767).should eq(2)
          adapter.bulk_chunk_rows(32_768).should eq(1)
        end
      end

      context "just past the boundary: columns in one row" do
        it "refuses 65,536 columns and Int32::MAX columns" do
          {65_536, Int32::MAX}.each do |count|
            expect_raises(ArgumentError, /\AA bulk write of #{count} columns exceeds the 65535 bind parameter limit of one row\z/) do
              adapter.bulk_chunk_rows(count)
            end
          end
        end

        it "refuses no columns and a negative count" do
          {0, -1, Int32::MIN}.each do |count|
            expect_raises(ArgumentError, /\AA bulk write needs at least one column\z/) { adapter.bulk_chunk_rows(count) }
          end
        end
      end

      it "writes exactly 65,535 placeholders for a full statement" do
        columns = Array.new(15) { |index| "c#{index}" }
        sql = adapter.bulk_insert_sql("items", columns, adapter.bulk_chunk_rows(15), NO_CONFLICT, nil)
        placeholder_count(sql, server == "MySQL" ? '?' : '$').should eq(65_535)
        sql.should contain("$65535") unless server == "MySQL"
      end
    end
  end
end
