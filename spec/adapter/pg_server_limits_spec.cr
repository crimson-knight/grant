require "../support/schema_fixture"

{% skip_file unless env("CURRENT_ADAPTER") == "pg" %}

private TABLE = "adapter_limits_pg"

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
  exec("INSERT INTO #{TABLE} (value) VALUES ($1)", value)
  scalar("SELECT value FROM #{TABLE}")
end

# Limits the PostgreSQL server decides, and the error Grant raises for each.
describe "PostgreSQL server limits" do
  after_all { exec("DROP TABLE IF EXISTS #{TABLE}") }

  describe "identifier length" do
    column_names = -> { SchemaFixture.adapter.catalog_columns(TABLE).map(&.name) }

    context "at the boundary: 63 bytes" do
      it "keeps the name" do
        {"c" * 63, "é" * 31 + "c"}.each do |name|
          exec("DROP TABLE IF EXISTS #{TABLE}")
          exec(%(CREATE TABLE #{TABLE} ("#{name}" integer)))
          column_names.call.should eq([name])
        end
      end
    end

    context "just past the boundary: 64 bytes" do
      # Neither Grant nor the server refuses it: the server cuts the name.
      it "stores the first 63 bytes, whole characters only" do
        {"c" * 64 => "c" * 63, "é" * 32 => "é" * 31}.each do |name, stored|
          exec("DROP TABLE IF EXISTS #{TABLE}")
          exec(%(CREATE TABLE #{TABLE} ("#{name}" integer)))
          column_names.call.should eq([stored])
        end
      end
    end
  end

  describe "varchar(n)" do
    context "at the boundary: n characters" do
      it "stores 5 characters, counted as characters" do
        create_column("varchar(5)")
        stored_after_inserting("ééééé").should eq("ééééé")
        stored_after_inserting("").should eq("")
      end

      it "accepts a declared size of 1 and of 10,485,760" do
        {"varchar(1)", "varchar(10485760)"}.each do |definition|
          create_column(definition)
          stored_after_inserting("a").should eq("a")
        end
      end
    end

    context "just past the boundary: n + 1 characters" do
      it "raises Grant::ValueTooLong and stores nothing" do
        create_column("varchar(5)")
        expect_raises(Grant::ValueTooLong, /\Avalue too long for type character varying\(5\)\z/) { stored_after_inserting("éééééé") }
        scalar("SELECT count(*) FROM #{TABLE}").should eq(0)
      end

      it "refuses a declared size of 0 and of 10,485,761" do
        expect_raises(Grant::StatementInvalid, /\Alength for type varchar must be at least 1\z/) { create_column("varchar(0)") }
        expect_raises(Grant::StatementInvalid, /\Alength for type varchar cannot exceed 10485760\z/) { create_column("varchar(10485761)") }
      end
    end
  end

  describe "integers" do
    {
      {"smallint", Int16::MIN.to_i64, Int16::MAX.to_i64},
      {"integer", Int32::MIN.to_i64, Int32::MAX.to_i64},
    }.each do |type, smallest, largest|
      it "at the boundary: stores both ends of #{type}" do
        create_column(type)
        stored_after_inserting(smallest).should eq(smallest)
        stored_after_inserting(largest).should eq(largest)
      end

      it "just past the boundary: refuses one outside #{type}" do
        create_column(type)
        {smallest - 1, largest + 1}.each do |number|
          expect_raises(Grant::StatementInvalid, /\Avalue "#{number}" is out of range for type #{type}\z/) { stored_after_inserting(number) }
        end
      end
    end

    it "at the boundary: stores both ends of bigint" do
      create_column("bigint")
      stored_after_inserting(Int64::MIN).should eq(Int64::MIN)
      stored_after_inserting(Int64::MAX).should eq(Int64::MAX)
    end

    it "just past the boundary: refuses one outside bigint, given as text" do
      create_column("bigint")
      {"-9223372036854775809", "9223372036854775808"}.each do |number|
        expect_raises(Grant::StatementInvalid, /\Avalue "#{number}" is out of range for type bigint\z/) { stored_after_inserting(number) }
      end
    end
  end

  describe "numeric(5, 2)" do
    context "at the boundary: 999.99 either side of zero" do
      it "stores both, and rounds digits past the scale" do
        create_column("numeric(5, 2)")
        stored_after_inserting("999.99").to_s.should eq("999.99")
        stored_after_inserting("-999.99").to_s.should eq("-999.99")
        stored_after_inserting("0.005").to_s.should eq("0.01")
      end
    end

    context "just past the boundary: 1000, and 999.995, which rounds to it" do
      it "raises Grant::StatementInvalid" do
        create_column("numeric(5, 2)")
        {"1000", "-1000", "999.995"}.each do |number|
          expect_raises(Grant::StatementInvalid, /\Anumeric field overflow\z/) { stored_after_inserting(number) }
        end
      end
    end
  end

  describe "declared numeric precision" do
    it "at the boundary: accepts 1 and 1,000" do
      {"numeric(1, 0)", "numeric(1000, 0)"}.each do |definition|
        create_column(definition)
        stored_after_inserting("9").to_s.should eq("9")
      end
    end

    it "just past the boundary: refuses 0 and 1,001" do
      {0, 1001}.each do |precision|
        expect_raises(Grant::StatementInvalid, /\ANUMERIC precision #{precision} must be between 1 and 1000\z/) { create_column("numeric(#{precision}, 0)") }
      end
    end
  end

  describe "unbounded numeric" do
    it "at the boundary: reads back 131,072 digits before the point and 16,383 after it" do
      create_column("numeric")
      text = "#{"9" * 131_072}.#{"9" * 16_383}"
      (stored_after_inserting(text).to_s == text).should be_true
    end

    it "just past the boundary: refuses 131,073 digits before the point" do
      create_column("numeric")
      expect_raises(Grant::StatementInvalid, /\Avalue overflows numeric format\z/) { stored_after_inserting("9" * 131_073) }
    end
  end

  describe "timestamps" do
    it "at the boundary: reads back the first and last microsecond a Time holds" do
      create_column("timestamp")
      {Time.utc(1, 1, 1), Time.utc(9999, 12, 31, 23, 59, 59, nanosecond: 999_999_000)}.each do |time|
        stored_after_inserting(time).should eq(time)
      end
    end

    it "keeps an array's microseconds as it keeps a single time's" do
      create_column("timestamp[]")
      time = Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 123_456_000)
      exec("INSERT INTO #{TABLE} (value) VALUES ($1)", [time])
      SchemaFixture.adapter.open { |db| db.query_one("SELECT value FROM #{TABLE}", as: Array(Time)) }.should eq([time])
    end

    # Neither Grant nor the server refuses digits past the microsecond.
    it "just past the boundary: rounds nanoseconds to microseconds" do
      create_column("timestamp")
      stored_after_inserting(Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 1)).should eq(Time.utc(2026, 1, 2, 3, 4, 5))
      stored_after_inserting(Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 999)).should eq(Time.utc(2026, 1, 2, 3, 4, 5, nanosecond: 1_000))
    end
  end

  describe "NOTIFY payload" do
    it "at the boundary: sends 7,999 bytes" do
      scalar("SELECT pg_notify('adapter_limits', $1)::text", "x" * 7_999).should eq("")
    end

    it "just past the boundary: refuses 8,000 bytes" do
      expect_raises(Grant::StatementInvalid, /\Apayload string too long\z/) { scalar("SELECT pg_notify('adapter_limits', $1)::text", "x" * 8_000) }
    end
  end
end
