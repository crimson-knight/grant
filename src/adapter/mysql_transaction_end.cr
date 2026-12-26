require "mysql"
require "./pool_support"

# InnoDB answers a deadlock, and with `innodb_rollback_on_timeout=ON` also a lock
# wait timeout, by rolling back the whole transaction. The session goes on
# without one, so the server would store every later statement on its own.
#
# This reopens the driver's connection on purpose: every error of the server
# passes `handle_err_packet`, also one in the middle of a result, and every
# statement passes `write_packet`, also one that was prepared earlier or that the
# app sends on the connection itself. When the mysql shard is upgraded, compare
# these two methods and `do_close`.
class MySql::Connection
  # `SERVER_STATUS_IN_TRANS` in the status flags of an OK packet.
  private GRANT_IN_TRANSACTION_FLAG = 1

  # `COM_PING`, which needs no privilege and changes nothing.
  private GRANT_PING_COMMAND = 0x0e_u8

  # Refuses to send anything in a transaction that the server has rolled back.
  def write_packet(seq = 0, &) : Nil
    if error = grant_transaction_ended_by
      raise Grant::StatementInvalid.new("The statement was not sent: the server has already rolled back this transaction (#{error.message}). Let that error leave the outermost transaction block, then run the whole block again.", cause: error)
    end
    previous_def(seq) { |packet| yield packet }
  end

  # Raises the server's error, and keeps it when it ended the transaction.
  def handle_err_packet(packet) : NoReturn
    previous_def
  rescue error : PacketError
    grant_end_transaction_by(error) if grant_in_transaction? && grant_transaction_over?(packet, error)
    raise error
  end

  # The driver says goodbye to the server first and closes the socket after it.
  def do_close : Nil
    grant_leave_transaction
    previous_def
  end

  # Whether the server rolled back the whole transaction at *error*. A deadlock
  # always does that. A lock wait timeout does it by a server setting and by the
  # kind of lock, so the server is asked, on this error only.
  private def grant_transaction_over?(packet : MySql::ReadPacket, error : PacketError) : Bool
    case Grant::Adapter::Mysql.errno(error)
    when 1213
      true
    when 1205
      packet.discard
      !grant_transaction_open_on_server?
    else
      false
    end
  end

  # Reads the status flags of the answer to a ping. Without a clear answer the
  # transaction counts as over, so that nothing is stored outside of it.
  private def grant_transaction_open_on_server? : Bool
    write_packet(&.write_byte(GRANT_PING_COMMAND))
    read_packet do |packet|
      return false unless packet.read_byte! == 0
      packet.read_lenenc_int # affected rows
      packet.read_lenenc_int # last insert id
      return packet.read_fixed_int(2) & GRANT_IN_TRANSACTION_FLAG != 0
    end
    false
  rescue error : IO::Error | DB::Error
    Grant::Log.warn(exception: error) { "No answer from MySQL after a lock wait timeout; its transaction counts as rolled back" }
    false
  end
end
