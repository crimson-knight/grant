require "spec"
require "socket"
require "../../../../src/grant/drivers/pg/pg"

private EMPTY_CONNINFO = Grant::PQ::ConnInfo.new(host: "127.0.0.1", port: "5432", database: "limits", user: "limits", password: nil, sslmode: :disable)

# A driver connection over a socket pair, and everything it wrote by the time
# the block returned. No server is involved.
private def bytes_written(& : Grant::PQ::Connection ->) : Bytes
  UNIXSocket.pair do |near, far|
    written = Channel(Bytes).new(1)
    spawn(name: "socket pair reader") { written.send(far.getb_to_end) }
    near.sync = false
    connection = Grant::PQ::Connection.new(near, EMPTY_CONNINFO)
    begin
      yield connection
    ensure
      near.close
    end
    return written.receive
  end
end

# A parameter that claims *size* bytes and holds none, so the size arithmetic
# can be checked at 2 GiB without the memory.
private def parameter_claiming(size : Int32) : Grant::PQ::Param
  Grant::PQ::Param.new(Bytes.empty, size, 1_i16)
end

private def null_parameters(count : Int32) : Array(Grant::PQ::Param)
  Array(Grant::PQ::Param).new(count) { Grant::PQ::Param.encode(nil) }
end

private def read_u16(bytes : Bytes, position : Int32) : UInt16
  IO::ByteFormat::NetworkEndian.decode(UInt16, bytes[position, 2])
end

describe Grant::PQ::Connection, "#send_bind_message" do
  describe "parameter count" do
    context "at the boundary: 0, 1, 32,767, 32,768 and 65,535 parameters" do
      {0, 1, 32_767, 32_768, 65_535}.each do |count|
        it "writes #{count} as an unsigned 16-bit count, twice, and a length that covers the message" do
          written = bytes_written(&.send_bind_message(null_parameters(count)))

          written[0].should eq('B'.ord)
          IO::ByteFormat::NetworkEndian.decode(Int32, written[1, 4]).should eq(written.size - 1)
          read_u16(written, 7).should eq(count)
          read_u16(written, 9 + 2 * count).should eq(count)
          written.size.should eq(1 + 4 + 1 + 1 + 2 + 2 * count + 2 + 4 * count + 2 + 2)
        end
      end
    end

    context "just past the boundary: 65,536 parameters" do
      it "refuses them and writes nothing" do
        written = bytes_written do |connection|
          expect_raises(Grant::PQ::TooManyParametersError, /\APostgreSQL bind parameter limit is 65535; got 65536\z/) do
            connection.send_bind_message(null_parameters(65_536))
          end
        end
        written.should be_empty
      end
    end
  end

  # The length field is an Int32 that counts itself. A message with one
  # parameter and no statement name takes 20 bytes besides the value.
  describe "message size" do
    context "at the boundary: 2,147,483,647 bytes" do
      it "accepts one parameter that fills the length field" do
        bytes_written(&.validate_bind_message_size([parameter_claiming(Int32::MAX - 20)], "")).should be_empty
      end

      it "accepts an empty message" do
        bytes_written(&.validate_bind_message_size([] of Grant::PQ::Param, "")).should be_empty
      end

      it "counts the statement name's bytes" do
        bytes_written(&.validate_bind_message_size([parameter_claiming(Int32::MAX - 22)], "é")).should be_empty
      end

      it "counts NULL as no value bytes" do
        parameters = [parameter_claiming(Int32::MAX - 26), Grant::PQ::Param.encode(nil)]
        bytes_written(&.validate_bind_message_size(parameters, "")).should be_empty
      end
    end

    context "just past the boundary: 2,147,483,648 bytes" do
      expected_message = /\AThe PostgreSQL message takes 2147483648 bytes; the protocol's length field holds at most 2147483647\z/

      it "refuses one parameter a byte too large and writes nothing" do
        written = bytes_written do |connection|
          expect_raises(Grant::PQ::MessageTooLargeError, expected_message) do
            connection.send_bind_message([parameter_claiming(Int32::MAX - 19)])
          end
        end
        written.should be_empty
      end

      it "refuses a statement name a byte too long" do
        bytes_written do |connection|
          expect_raises(Grant::PQ::MessageTooLargeError, expected_message) do
            connection.validate_bind_message_size([parameter_claiming(Int32::MAX - 21)], "é")
          end
        end
      end

      it "refuses parameters whose sizes add up past it" do
        written = bytes_written do |connection|
          expect_raises(Grant::PQ::MessageTooLargeError, /\AThe PostgreSQL message takes 6442450973 bytes; /) do
            connection.send_bind_message([parameter_claiming(Int32::MAX)] * 3)
          end
        end
        written.should be_empty
      end
    end
  end
end
