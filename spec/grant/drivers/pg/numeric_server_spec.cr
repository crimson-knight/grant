require "spec"

{% skip_file unless env("CURRENT_ADAPTER") == "pg" %}

require "../../../../src/grant/drivers/pg/pg"
require "../../../../src/grant/drivers/pg/pg_ext/big_decimal"
require "../../../../src/grant/drivers/pg/pg_ext/big_rational"

# Numerics as the server itself sends and converts them.
private def with_numeric_db(& : DB::Database ->)
  DB.open(ENV["PG_DATABASE_URL"]? || "postgres:///") { |db| yield db }
end

describe "A numeric read from PostgreSQL" do
  context "at the boundary: the largest numeric" do
    it "has the digits that PostgreSQL writes" do
      with_numeric_db do |db|
        db.query("SELECT v, v::text FROM (SELECT (repeat('9', 131072) || '.' || repeat('9', 16383))::numeric AS v) AS t") do |result|
          result.each do
            numeric = result.read(Grant::PG::Numeric)
            numeric.ndigits.should eq(36_864)
            numeric.to_s.should eq(result.read(String))
          end
        end
      end
    end
  end

  it "converts to the Float64 that PostgreSQL converts it to" do
    list_of_texts = [
      "0", "-1", "0.1", "2566.1918905000002000", "123456789012345678901234567890.1234567890123456789",
      "1.00000000000000011102230246251565404236316680908203125",
      "1.000000000000000111022302462515654042363166809082031250000001",
      "0.#{"3" * 400}", "-1.#{"0001" * 4_095}", "1.7976931348623157e308", "1e-300", "NaN",
    ]
    with_numeric_db do |db|
      list_of_texts.each do |text|
        db.query("SELECT $1::numeric, $1::numeric::float8", text) do |result|
          result.each do
            converted = result.read(Grant::PG::Numeric).to_f64
            expected = result.read(Float64)
            converted.to_s.should eq(expected.to_s)
          end
        end
      end
    end
  end

  it "converts a whole number ending in zeros to BigDecimal and BigRational" do
    with_numeric_db do |db|
      numeric = db.query_one("SELECT 100000000::numeric", as: Grant::PG::Numeric)
      numeric.to_big_d.should eq(BigDecimal.new(100_000_000))
      numeric.to_big_r.should eq(BigRational.new(100_000_000, 1))
    end
  end
end
