require "../../spec_helper"

private alias Dialect = Grant::Schema::Dialect
private alias TypeCatalog = Grant::Schema::TypeCatalog

private def index_sql(name : String, dialect : Dialect) : String
  Grant::Schema::IndexDefinition.new("items", ["code"], name).to_sql(dialect)
end

private def refined(dialect : Dialect, key : String, base : String, limit : Int32) : String
  TypeCatalog.refine(dialect, key, base, limit)
end

describe Grant::Schema::IndexDefinition do
  describe "#to_sql" do
    it "writes the index's name, table and columns" do
      index_sql("index_items_on_code", Dialect::Pg).should eq(%(CREATE INDEX "index_items_on_code" ON "items" ("code")))
      index_sql("index_items_on_code", Dialect::Mysql).should eq("CREATE INDEX `index_items_on_code` ON `items` (`code`)")
    end

    context "at the boundary: names of 1 and 63 bytes on PostgreSQL, 64 characters on MySQL" do
      it "accepts them" do
        index_sql("i", Dialect::Pg).should contain(%("i"))
        index_sql("i" * 63, Dialect::Pg).should contain(%("#{"i" * 63}"))
        index_sql("é" * 31 + "i", Dialect::Pg).should contain(%("#{"é" * 31}i"))
        index_sql("i" * 64, Dialect::Mysql).should contain("`#{"i" * 64}`")
        index_sql("é" * 64, Dialect::Mysql).should contain("`#{"é" * 64}`")
      end
    end

    context "just past the boundary: names of 64 bytes on PostgreSQL, 65 characters on MySQL" do
      it "refuses them, counting PostgreSQL's in bytes" do
        {"i" * 64, "é" * 32}.each do |name|
          expect_raises(Grant::Schema::InvalidDefinition, /\AIndex name '#{name}' is longer than 63 bytes\z/) { index_sql(name, Dialect::Pg) }
        end
        {"i" * 65, "é" * 65}.each do |name|
          expect_raises(Grant::Schema::InvalidDefinition, /\AIndex name '#{name}' is longer than 64 characters\z/) { index_sql(name, Dialect::Mysql) }
        end
      end
    end
  end
end

# The names and column types Grant writes for PostgreSQL and MySQL. Every
# statement is text here; no server is involved.
describe "PostgreSQL and MySQL names and column types" do
  describe "generated constraint names" do
    context "at the boundary: 60 characters" do
      it "keeps the name whole" do
        Grant::Schema::Naming.constraint_name("uniq", "t", "a" * 53).should eq("uniq_t_#{"a" * 53}")
      end
    end

    context "just past the boundary: 61 characters" do
      it "keeps 50 and adds a digest, 59 in all" do
        shortened = Grant::Schema::Naming.constraint_name("uniq", "t", "a" * 54)
        shortened.should match(/\Auniq_t_a{43}_[0-9a-f]{8}\z/)
        shortened.size.should eq(59)
        shortened.should_not eq(Grant::Schema::Naming.constraint_name("uniq", "t", "a" * 55))
      end
    end
  end

  describe "advisory lock names on MySQL, which allows 64 characters" do
    context "at the boundary: an empty key and a 58-byte key" do
      it "keeps the key" do
        Grant::AdvisoryLock.mysql_name("").should eq("grant:")
        Grant::AdvisoryLock.mysql_name("k" * 58).should eq("grant:#{"k" * 58}")
        Grant::AdvisoryLock.mysql_name("é" * 29).should eq("grant:#{"é" * 29}")
      end
    end

    context "just past the boundary: a 59-byte key" do
      it "hashes the key" do
        {"k" * 59, "é" * 29 + "k"}.each do |key|
          Grant::AdvisoryLock.mysql_name(key).should match(/\Agrant:[0-9a-f]{32}\z/)
        end
      end
    end
  end

  describe "integer column width in bytes" do
    context "at the boundary: 1 to 8, and where the type changes" do
      it "picks the narrowest type" do
        {1 => "SMALLINT", 2 => "SMALLINT", 3 => "INTEGER", 4 => "INTEGER", 5 => "BIGINT", 8 => "BIGINT"}.each do |limit, type|
          TypeCatalog.integer_type(Dialect::Pg, limit).should eq(type)
        end
        {1 => "TINYINT", 2 => "SMALLINT", 3 => "MEDIUMINT", 4 => "INT", 5 => "BIGINT", 8 => "BIGINT"}.each do |limit, type|
          TypeCatalog.integer_type(Dialect::Mysql, limit).should eq(type)
        end
      end
    end

    context "just past the boundary: 0 and 9 bytes" do
      it "refuses them" do
        {Dialect::Pg, Dialect::Mysql}.each do |dialect|
          {0, 9, -1, Int32::MIN, Int32::MAX}.each do |limit|
            expect_raises(Grant::Schema::InvalidDefinition, /\ANo integer type has limit: #{limit}\z/) { TypeCatalog.integer_type(dialect, limit) }
          end
        end
      end
    end
  end

  describe "MySQL blob size in bytes" do
    context "at the boundary: the largest size of each type" do
      it "picks the smallest type that holds it" do
        {1 => "TINYBLOB", 255 => "TINYBLOB", 65_535 => "BLOB", 16_777_215 => "MEDIUMBLOB", Int32::MAX => "LONGBLOB"}.each do |limit, type|
          refined(Dialect::Mysql, "Bytes", "BLOB", limit).should eq(type)
        end
      end
    end

    context "just past the boundary: one byte more" do
      it "picks the next type" do
        {256 => "BLOB", 65_536 => "MEDIUMBLOB", 16_777_216 => "LONGBLOB"}.each do |limit, type|
          refined(Dialect::Mysql, "Bytes", "BLOB", limit).should eq(type)
        end
      end
    end
  end

  describe "MySQL text size in bytes" do
    text_type = ->(limit : Int32) { Grant::Schema::ColumnDefinition.new("body", Grant::Schema::ColumnKind::Text, limit: limit).sql_type(Dialect::Mysql) }

    context "at the boundary: the largest size of each type" do
      it "picks the smallest type that holds it" do
        {1 => "TINYTEXT", 255 => "TINYTEXT", 65_535 => "TEXT", 16_777_215 => "MEDIUMTEXT", Int32::MAX => "LONGTEXT"}.each do |limit, type|
          text_type.call(limit).should eq(type)
        end
      end
    end

    context "just past the boundary: one byte more" do
      it "picks the next type" do
        {256 => "TEXT", 65_536 => "MEDIUMTEXT", 16_777_216 => "LONGTEXT"}.each do |limit, type|
          text_type.call(limit).should eq(type)
        end
      end
    end
  end

  describe "a decimal's scale" do
    it "needs a precision" do
      expect_raises(Grant::Schema::InvalidDefinition, /\Ascale: 2 needs a precision:\z/) do
        TypeCatalog.refine(Dialect::Pg, "BigDecimal", "NUMERIC", nil, nil, 2)
      end
    end
  end
end

private class ExposedStatementCache < Grant::Adapter::Pg
  def statement_for(table : String, & : -> String) : String
    cached_insert_statement(table, ["code"]) { yield }
  end
end

describe Grant::Adapter::Base, "INSERT statement cache" do
  it "keeps 512 statements and starts over with the 513th" do
    adapter = ExposedStatementCache.new(name: "statement_cache_limits", url: "postgres://localhost/statement_cache_limits")
    builds = 0
    build = ->(table : String) { adapter.statement_for(table) { builds += 1; "INSERT INTO #{table}" } }

    512.times { |index| build.call("t#{index}") }
    builds.should eq(512)
    build.call("t0").should eq("INSERT INTO t0")
    build.call("t511").should eq("INSERT INTO t511")
    builds.should eq(512)

    build.call("t512").should eq("INSERT INTO t512")
    builds.should eq(513)
    build.call("t512")
    builds.should eq(513)
    build.call("t0").should eq("INSERT INTO t0")
    builds.should eq(514)
  end
end
