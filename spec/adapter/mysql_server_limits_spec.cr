require "../support/schema_fixture"

{% skip_file unless env("CURRENT_ADAPTER") == "mysql" %}

private TABLE = "adapter_limits_mysql"

private def exec(sql : String, *args) : Nil
  SchemaFixture.adapter.open(sql) { |db| db.exec(sql, *args) }
end

private def scalar(sql : String, *args)
  SchemaFixture.adapter.open(sql) { |db| db.scalar(sql, *args) }
end

private def create_column(definition : String) : Nil
  exec("DROP TABLE IF EXISTS #{TABLE}")
  exec("CREATE TABLE #{TABLE} (value #{definition})")
end

private def stored_after_inserting(value)
  exec("DELETE FROM #{TABLE}")
  exec("INSERT INTO #{TABLE} (value) VALUES (?)", value)
  scalar("SELECT value FROM #{TABLE}")
end

# Limits the MySQL server decides in its default (strict) SQL mode, and the
# error Grant raises for each.
describe "MySQL server limits" do
  after_all { exec("DROP TABLE IF EXISTS #{TABLE}") }

  describe "identifier length" do
    it "at the boundary: keeps 64 characters, counted as characters" do
      {"c" * 64, "é" * 64}.each do |name|
        exec("DROP TABLE IF EXISTS #{TABLE}")
        exec("CREATE TABLE #{TABLE} (`#{name}` INT)")
        SchemaFixture.adapter.catalog_columns(TABLE).map(&.name).should eq([name])
      end
    end

    it "just past the boundary: refuses 65 characters" do
      exec("DROP TABLE IF EXISTS #{TABLE}")
      expect_raises(Grant::StatementInvalid, /\AIdentifier name '#{"c" * 65}' is too long\z/) do
        exec("CREATE TABLE #{TABLE} (`#{"c" * 65}` INT)")
      end
    end
  end

  describe "parameters in one statement" do
    {65_535, 65_536}.each do |count|
      sql = "SELECT 1 IN (#{Array.new(count, "?").join(',')})"

      if count == 65_535
        it "at the boundary: binds 65,535" do
          SchemaFixture.adapter.open(sql) { |db| db.scalar(sql, args: Array.new(count, 1)) }.should eq(1)
        end
      else
        it "just past the boundary: refuses 65,536" do
          expect_raises(Grant::StatementInvalid, /\APrepared statement contains too many placeholders\z/) do
            SchemaFixture.adapter.open(sql) { |db| db.scalar(sql, args: Array.new(count, 1)) }
          end
        end
      end
    end
  end

  describe "strings and blobs" do
    it "at the boundary: stores a full VARCHAR(5), counted as characters" do
      create_column("VARCHAR(5)")
      stored_after_inserting("ééééé").should eq("ééééé")
      stored_after_inserting("").should eq("")
    end

    it "just past the boundary: raises Grant::ValueTooLong and stores nothing" do
      create_column("VARCHAR(5)")
      expect_raises(Grant::ValueTooLong, /\AData too long for column 'value' at row 1\z/) { stored_after_inserting("éééééé") }
      scalar("SELECT COUNT(*) FROM #{TABLE}").should eq(0)
    end

    {"TINYBLOB" => 255, "BLOB" => 65_535}.each do |type, largest|
      it "at the boundary: stores #{largest} bytes in a #{type}" do
        create_column(type)
        value = Bytes.new(largest, 7_u8)
        (stored_after_inserting(value) == value).should be_true
      end

      it "just past the boundary: refuses #{largest + 1} bytes in a #{type}" do
        create_column(type)
        expect_raises(Grant::ValueTooLong, /\AData too long for column 'value' at row 1\z/) { stored_after_inserting(Bytes.new(largest + 1, 7_u8)) }
      end
    end

    it "counts TINYTEXT in bytes" do
      create_column("TINYTEXT")
      stored_after_inserting("é" * 127 + "e").should eq("é" * 127 + "e")
      expect_raises(Grant::ValueTooLong, /\AData too long for column 'value' at row 1\z/) { stored_after_inserting("é" * 128) }
    end
  end

  describe "integers" do
    {
      {"TINYINT", Int8::MIN.to_i64, Int8::MAX.to_i64},
      {"SMALLINT", Int16::MIN.to_i64, Int16::MAX.to_i64},
      {"MEDIUMINT", -8_388_608_i64, 8_388_607_i64},
      {"INT", Int32::MIN.to_i64, Int32::MAX.to_i64},
    }.each do |type, smallest, largest|
      it "at the boundary: stores both ends of #{type}" do
        create_column(type)
        stored_after_inserting(smallest).should eq(smallest)
        stored_after_inserting(largest).should eq(largest)
      end

      it "just past the boundary: refuses one outside #{type}" do
        create_column(type)
        {smallest - 1, largest + 1}.each do |number|
          expect_raises(Grant::StatementInvalid, /\AOut of range value for column 'value' at row 1\z/) { stored_after_inserting(number) }
        end
      end
    end

    it "at the boundary: stores both ends of BIGINT" do
      create_column("BIGINT")
      stored_after_inserting(Int64::MIN).should eq(Int64::MIN)
      stored_after_inserting(Int64::MAX).should eq(Int64::MAX)
    end

    it "just past the boundary: refuses one outside BIGINT, given as text" do
      create_column("BIGINT")
      {"-9223372036854775809", "9223372036854775808"}.each do |number|
        expect_raises(Grant::StatementInvalid, /\AOut of range value for column 'value' at row 1\z/) { stored_after_inserting(number) }
      end
    end
  end

  describe "DECIMAL" do
    exact_text = -> { scalar("SELECT CAST(value AS CHAR) FROM #{TABLE}") }

    it "at the boundary: stores 999.99 either side of zero in DECIMAL(5, 2)" do
      create_column("DECIMAL(5, 2)")
      {"999.99", "-999.99"}.each do |number|
        stored_after_inserting(number)
        exact_text.call.should eq(number)
      end
    end

    it "just past the boundary: refuses 1000 in DECIMAL(5, 2)" do
      create_column("DECIMAL(5, 2)")
      {"1000", "-1000"}.each do |number|
        expect_raises(Grant::StatementInvalid, /\AOut of range value for column 'value' at row 1\z/) { stored_after_inserting(number) }
      end
    end

    it "at the boundary: declares and stores DECIMAL(65, 30)" do
      create_column("DECIMAL(65, 30)")
      number = "#{"9" * 35}.#{"9" * 30}"
      exec("INSERT INTO #{TABLE} (value) VALUES (?)", number)
      exact_text.call.should eq(number)
    end

    it "just past the boundary: refuses a precision of 66 and a scale of 31" do
      expect_raises(Grant::StatementInvalid, /\AToo.big precision 66 specified for .*'value'\. Maximum is 65\.\z/) { create_column("DECIMAL(66, 0)") }
      expect_raises(Grant::StatementInvalid, /\AToo.big scale 31 specified for .*'value'\. Maximum is 30\.\z/) { create_column("DECIMAL(65, 31)") }
    end
  end

  describe "fractional second digits" do
    it "at the boundary: accepts 0 and 6" do
      time = Time.utc(2026, 1, 2, 3, 4, 5)
      {"DATETIME(0)", "DATETIME(6)"}.each do |definition|
        create_column(definition)
        stored_after_inserting(time).should eq(time)
      end
    end

    it "just past the boundary: refuses 7" do
      expect_raises(Grant::StatementInvalid, /\AToo.big precision 7 specified for .*'value'\. Maximum is 6\.\z/) { create_column("DATETIME(7)") }
    end
  end

  # `Time` columns are TIMESTAMP(6) by default on MySQL.
  describe "TIMESTAMP range" do
    in_utc = ->(literal : String) do
      SchemaFixture.adapter.with_connection do |connection|
        connection.exec("SET time_zone = '+00:00'")
        begin
          connection.exec("INSERT INTO #{TABLE} (value) VALUES (?)", literal)
        ensure
          connection.exec("SET time_zone = DEFAULT")
        end
      end
    end

    it "at the boundary: stores 1970-01-01 00:00:01 and 2038-01-19 03:14:07 UTC" do
      create_column("TIMESTAMP(6) NULL")
      in_utc.call("1970-01-01 00:00:01")
      in_utc.call("2038-01-19 03:14:07")
      scalar("SELECT COUNT(*) FROM #{TABLE}").should eq(2)
    end

    it "just past the boundary: refuses one second either way" do
      create_column("TIMESTAMP(6) NULL")
      {"1970-01-01 00:00:00", "2038-01-19 03:14:08"}.each do |literal|
        expect_raises(MySql::Connection::PacketError, /\AIncorrect datetime value: '#{literal}' for column 'value' at row 1\z/) { in_utc.call(literal) }
      end
    end
  end

  describe "advisory lock names" do
    it "takes locks on keys of 58 bytes, 59 bytes and 1,000 bytes" do
      {58, 59, 1_000}.each do |size|
        Grant.with_advisory_lock("k" * size, SchemaFixture.adapter) { size }.should eq(size)
      end
    end
  end
end
