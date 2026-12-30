# Stands in for a database that refuses a statement about a transaction. Grant asks
# it right before it sends one. An error raised here takes the way of one that the
# database gives, and the statement stays unsent.
module RefusedStatement
  class_property on_send : Proc(String, Nil)?

  # Calls *on_send* with each statement about a transaction while the block runs.
  def self.listen(on_send : Proc(String, Nil), & : -> T) : T forall T
    before = @@on_send
    @@on_send = on_send
    begin
      yield
    ensure
      @@on_send = before
    end
  end
end

module Grant::Transaction
  private def self.send_control(conn : DB::Connection, adapter : Grant::Adapter::Base, statement : String) : Nil
    begin
      RefusedStatement.on_send.try(&.call(statement))
    rescue error
      raise adapter.translate_exception(error, statement)
    end
    previous_def
  end
end
