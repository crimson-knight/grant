require "spec"
require "socket"
require "../../../../src/grant/drivers/pg/pg"

private alias Frame = Grant::PQ::Frame

private FRAME_CONNINFO = Grant::PQ::ConnInfo.new(host: "127.0.0.1", port: "5432", database: "limits", user: "limits", password: nil, sslmode: :disable)

# The arguments in network byte order, as a server sends them.
private def wire(*parts) : Bytes
  io = IO::Memory.new
  parts.each do |part|
    case part
    when Bytes  then io.write(part)
    when String then io << part
    when Int    then io.write_bytes(part, IO::ByteFormat::NetworkEndian)
    end
  end
  io.to_slice
end

# A driver connection that reads *bytes* and then the end of the stream.
private def reading(bytes : Bytes, & : Grant::PQ::Connection ->) : Nil
  UNIXSocket.pair do |near, far|
    spawn(name: "socket pair writer") do
      far.write(bytes)
      far.close
    end
    yield Grant::PQ::Connection.new(near, FRAME_CONNINFO)
  end
end

private def row_description(count : UInt16) : Bytes
  io = IO::Memory.new
  io.write_bytes count, IO::ByteFormat::NetworkEndian
  count.times { |index| io << 'c' << index << '\0'; io.write(Bytes.new(18)) }
  io.to_slice
end

describe Grant::PQ::Connection, "frame lengths" do
  context "at the boundary: a length of 4, which counts only itself" do
    it "reads an empty frame and stays open" do
      reading(wire("1", 4)) do |connection|
        connection.read.should be_a(Frame::ParseComplete)
        connection.soc.closed?.should be_false
      end
    end
  end

  context "just past the boundary: lengths below 4" do
    it "refuses 3, 0 and -1 and closes the connection" do
      {3, 0, -1}.each do |length|
        reading(wire("1", length)) do |connection|
          expect_raises(ArgumentError, /\ANegative Pointer#malloc size\z/) { connection.read }
          connection.soc.closed?.should be_true
        end
      end
    end

    it "refuses Int32::MIN and closes the connection" do
      reading(wire("1", Int32::MIN)) do |connection|
        expect_raises(OverflowError, /\AArithmetic overflow\z/) { connection.read }
        connection.soc.closed?.should be_true
      end
    end
  end

  it "reports a frame cut short as the end of the stream" do
    reading(wire("1", 5)) do |connection|
      expect_raises(IO::EOFError, /\AEnd of file reached\z/) { connection.read }
    end
  end
end

describe Grant::PQ::Connection, "#read_data_row" do
  context "at the boundary: columns and value sizes" do
    it "reads 0 columns and 65,535 NULL columns" do
      {0_u16, 65_535_u16}.each do |count|
        nulls = Bytes.new(count.to_i32 * 4, 0xff_u8)
        reading(wire(6 + nulls.size, count, nulls)) do |connection|
          connection.read_data_row { |row| row.should eq(Array(Bytes?).new(count.to_i32, nil)) }
        end
      end
    end

    it "tells an empty value (0) from NULL (-1)" do
      reading(wire(15, 3_u16, 0, -1, 1, Bytes[7])) do |connection|
        connection.read_data_row { |row| row.should eq([Bytes.empty, nil, Bytes[7]]) }
      end
    end
  end

  context "just past the boundary: a value size of -2" do
    it "refuses it" do
      {-2, Int32::MIN}.each do |size|
        reading(wire(10, 1_u16, size)) do |connection|
          expect_raises(ArgumentError, /\ANegative Pointer#malloc size\z/) { connection.read_data_row { } }
        end
      end
    end
  end
end

describe Grant::PQ::Frame::RowDescription do
  context "at the boundary: 0, 1,664 (PostgreSQL's most) and 65,535 columns" do
    {0_u16, 1_664_u16, 65_535_u16}.each do |count|
      it "reads #{count} columns" do
        frame = Frame::RowDescription.new(row_description(count))
        frame.nfields.should eq(count)
        frame.fields.size.should eq(count)
        frame.fields.last.name.should eq("c#{count - 1}") if count > 0
      end
    end
  end

  context "just past the boundary: fewer columns than the count says" do
    it "refuses a count with no columns, half a column, and no count" do
      {Bytes[0, 1], Bytes[0, 1, 99, 0], Bytes[0], Bytes.empty}.each do |bytes|
        expect_raises(IndexError, /\AIndex out of bounds\z/) { Frame::RowDescription.new(bytes) }
      end
    end
  end
end

describe Grant::PQ::Frame::ParameterDescription do
  context "at the boundary: 0 and 65,535 parameters" do
    {0_u16, 65_535_u16}.each do |count|
      it "reads #{count} type OIDs" do
        frame = Frame::ParameterDescription.new(wire(count, Bytes.new(count.to_i32 * 4)))
        frame.nparameters.should eq(count)
        frame.list_of_parameter_type_oids.size.should eq(count)
      end
    end
  end

  context "just past the boundary: fewer OIDs than the count says" do
    it "refuses it" do
      expect_raises(IndexError, /\AIndex out of bounds\z/) { Frame::ParameterDescription.new(Bytes[0, 1, 0]) }
    end
  end
end

describe Grant::PQ::Frame::CommandComplete, "#rows_affected" do
  context "at the boundary: 0 and Int64::MAX rows" do
    it "reads both" do
      Frame::CommandComplete.new("INSERT 0 0\0".to_slice).rows_affected.should eq(0_i64)
      Frame::CommandComplete.new("UPDATE 9223372036854775807\0".to_slice).rows_affected.should eq(Int64::MAX)
    end
  end

  context "just past the boundary: Int64::MAX + 1 rows, and no count" do
    it "reads 0" do
      Frame::CommandComplete.new("UPDATE 9223372036854775808\0".to_slice).rows_affected.should eq(0_i64)
      Frame::CommandComplete.new("BEGIN\0".to_slice).rows_affected.should eq(0_i64)
    end
  end
end

describe Grant::PQ::Frame::ReadyForQuery do
  it "accepts I, T and E" do
    statuses = {'I', 'T', 'E'}.map { |letter| Frame::ReadyForQuery.new(Bytes[letter.ord]).transaction_status }
    statuses.should eq({Frame::ReadyForQuery::Status::Idle, Frame::ReadyForQuery::Status::Transaction, Frame::ReadyForQuery::Status::Error})
  end

  it "refuses any other status" do
    expect_raises(ArgumentError, /\AUnknown enum Grant::PQ::Frame::ReadyForQuery::Status value: 88\z/) { Frame::ReadyForQuery.new(Bytes['X'.ord]) }
  end
end

describe Grant::PQ::Frame::Authentication do
  context "at the boundary: types 0 and 12" do
    it "accepts both" do
      Frame::Authentication.new(wire(0)).type.should eq(Frame::Authentication::Type::OK)
      Frame::Authentication.new(wire(12)).type.should eq(Frame::Authentication::Type::SASLFinal)
    end
  end

  context "just past the boundary: types -1, 1 and 13, and a short frame" do
    it "refuses them" do
      {-1, 1, 13}.each do |type|
        expect_raises(ArgumentError, /\AUnknown enum Grant::PQ::Frame::Authentication::Type value: #{type}\z/) { Frame::Authentication.new(wire(type)) }
      end
      expect_raises(IndexError, /\AIndex out of bounds\z/) { Frame::Authentication.new(Bytes[0, 0, 0]) }
    end
  end
end

describe Grant::PQ::ConnInfo, "port" do
  context "at the boundary: an Int32" do
    it "keeps 0, 65535 and Int32::MAX as given" do
      {"0", "65535", "2147483647"}.each do |port|
        Grant::PQ::ConnInfo.new(host: "db", port: port, database: "limits", user: "limits", password: "agentc-placeholder:local-dev-only").port.to_s.should eq(port)
      end
    end
  end

  context "just past the boundary: text that is no Int32" do
    it "refuses Int32::MAX + 1, empty text and a word" do
      {"2147483648", "", "abc"}.each do |port|
        expect_raises(ArgumentError, /\AInvalid Int32: "#{port}"\z/) do
          Grant::PQ::ConnInfo.new(host: "db", port: port, database: "limits", user: "limits", password: "agentc-placeholder:local-dev-only")
        end
      end
    end
  end

  context "just past the boundary: ports TCP does not have" do
    it "refuses -1 and 65,536 when the connection opens" do
      {-1, 65_536}.each do |port|
        conninfo = Grant::PQ::ConnInfo.new(host: "127.0.0.1", port: port, database: "limits", user: "limits", password: "agentc-placeholder:local-dev-only", sslmode: :disable)
        expect_raises(Grant::PQ::ConnectionError, /\ACannot establish connection\z/) { Grant::PQ::Connection.new(conninfo) }
      end
    end
  end
end
