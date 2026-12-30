require "./journal_flags"

# UNION ALL of two and three SELECTs, each giving zero to two rows and then
# ending or failing, read for every number of rows and then read again from the
# start. Each SELECT writes down when it is opened, asked for a row, and done.
module CompoundStreamWalk
  extend self

  alias Value = Grant::SQLiteEngine::Value
  alias Query = Grant::SQLiteEngine::Query

  # One SELECT: how many rows it gives, and whether it then fails.
  record Arm, row_count : UInt8, fails : Bool

  ARMS = (0_u8..2_u8).flat_map { |count| [Arm.new(count, false), Arm.new(count, true)] }

  # A SELECT that adds what happens to it to the shared *trace*.
  class WatchedProducer < Query::Producer
    @given = 0_u8

    def initialize(@place : UInt8, @arm : Arm, @trace : Array(String))
    end

    def open(frame : Query::Frame) : Nil
      @given = 0_u8
      @trace << "open #{@place}"
    end

    def next_row(frame : Query::Frame) : Array(Value)?
      if @given < @arm.row_count
        @given += 1
        @trace << "row #{@place}.#{@given}"
        return [@place.to_i64, @given.to_i64] of Value
      end
      if @arm.fails
        @trace << "fail #{@place}"
        raise Grant::SQLiteEngine::SQLError.new("SELECT #{@place} fails")
      end
      @trace << "end #{@place}"
      nil
    end
  end

  # What has happened once *reads* rows were asked for: the SELECTs follow one
  # another in written order, each is opened when a row of it is needed, and
  # nothing is touched past the last row asked for.
  def expected_trace(arms : Array(Arm), reads : UInt8) : Array(String)
    trace = [] of String
    left = reads
    arms.each_with_index do |arm, place|
      return trace if left == 0
      trace << "open #{place}"
      arm.row_count.times do |index|
        return trace if left == 0
        trace << "row #{place}.#{index + 1}"
        left -= 1
      end
      return trace if left == 0
      trace << (arm.fails ? "fail #{place}" : "end #{place}")
      return trace if arm.fails
    end
    trace
  end

  # Reads up to *reads* rows, and gives what the caller got.
  def rows_read(producer : Query::Producer, frame : Query::Frame, reads : UInt8) : Array(String)
    producer.open(frame)
    list_of_rows = [] of String
    reads.times do
      row = producer.next_row(frame)
      break unless row
      list_of_rows << "row #{row[0]}.#{row[1]}"
    end
    list_of_rows
  rescue error : Grant::SQLiteEngine::SQLError
    (list_of_rows || [] of String) << error.message.to_s
  end

  # Yields each list of SELECTs with each number of rows, one past all of them
  # included.
  def each_case(& : Array(Arm), UInt8 ->) : Nil
    {2, 3}.each do |count|
      Array.each_product(Array.new(count, ARMS)) do |arms|
        (0_u8..arms.sum(0_u8, &.row_count) + 1_u8).each { |reads| yield arms.dup, reads }
      end
    end
  end

  # Runs every case twice over on one producer, the second time to the end.
  # Returns the differences and the number of cases.
  def list_of_faults(frame : Query::Frame) : {Array(String), UInt32}
    faults = [] of String
    case_count = 0_u32
    each_case do |arms, reads|
      case_count += 1
      trace = [] of String
      inputs = arms.map_with_index { |arm, place| WatchedProducer.new(place.to_u8, arm, trace).as(Query::Producer) }
      operators = Array.new(arms.size - 1, Grant::SQLiteEngine::SQL::CompoundOperator::UnionAll)
      producer = Query::CompoundProducer.new(inputs, operators, [] of Grant::SQLiteEngine::Collation)
      {reads, 7_u8}.each do |asked|
        trace.clear
        got = rows_read(producer, frame, asked)
        expected = expected_trace(arms, asked)
        given = expected.select(&.starts_with?("row")) + expected.select(&.starts_with?("fail")).map { |step| "SELECT #{step.lchop("fail ")} fails" }
        next if trace == expected && got == given
        faults << "#{arms.map { |arm| "#{arm.row_count}#{"!" if arm.fails}" }.join(" + ")}, #{asked} rows: #{trace} and not #{expected}, giving #{got}"
      end
    end
    {faults, case_count}
  end
end
