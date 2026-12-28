{% skip_file unless (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}

require "../../../spec_helper"
require "../../../support/sqlite_engine/reference_library"

# A float column keeps every digit of its sum: only the sum of a decimal column
# is read at 15 digits.
class FloatSumReading < Grant::Base
  connection sqlite
  table float_sum_readings

  column id : Int64, primary: true
  column ratio : Float64
end

describe "the sum of a float column over the chunks of an IN list" do
  before_each { FloatSumReading.migrator.drop_and_create }
  after_all { FloatSumReading.migrator.drop }

  # An SQLite before 3.53 writes the sum of a chunk with 15 digits.
  it_with_the_reference_library "is the sum of the whole list, to the last digit" do
    ids = {0.1, 0.2, 0.0}.map { |ratio| FloatSumReading.create!(ratio: ratio).id! }.to_a
    whole = FloatSumReading.where(id: ids)

    whole.sum(:ratio).should eq(0.30000000000000004)
    whole.in_chunks(of: 2_u32).sum(:ratio).should eq(0.30000000000000004)
    whole.in_chunks(of: 2_u32).avg(:ratio).should eq(0.30000000000000004 / 3)
  end
end
