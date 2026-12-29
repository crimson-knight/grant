require "log"

# A log backend that raises when Grant writes one of the refused statements to its
# transaction log, as a full disk or a faulty formatter would.
class FailingTransactionLog < Log::Backend
  # Binds a backend that raises *failure* for each statement that starts with one
  # of *refused*, and unbinds it after the block.
  def self.refuse(refused : Array(String), failure : ::Exception, &block : ->) : Nil
    backend = new(refused, failure)
    Log.builder.bind("grant.transaction", Log::Severity::Debug, backend)
    begin
      block.call
    ensure
      Log.builder.unbind("grant.transaction", Log::Severity::Debug, backend)
    end
  end

  def initialize(@refused : Array(String), @failure : ::Exception)
    super(:direct)
  end

  def write(entry : Log::Entry) : Nil
    raise @failure if @refused.any? { |statement| entry.message.starts_with?(statement) }
  end
end
