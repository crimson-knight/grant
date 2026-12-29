require "log"

# A log backend that raises when Grant writes one of the refused statements to its
# transaction log, as a full disk or a faulty formatter would.
class FailingTransactionLog < Log::Backend
  # Binds a backend that raises *failure* for each statement that starts with one
  # of *refused*, yields it, and unbinds it after the block.
  def self.refuse(refused : Array(String), failure : ::Exception, &block : FailingTransactionLog ->) : Nil
    backend = new(refused, failure)
    Log.builder.bind("grant.transaction", Log::Severity::Debug, backend)
    begin
      block.call(backend)
    ensure
      Log.builder.unbind("grant.transaction", Log::Severity::Debug, backend)
    end
  end

  def initialize(@refused : Array(String), @failure : ::Exception)
    super(:direct)
    @accepting = false
  end

  # Takes every statement of the block, such as the savepoint of a save.
  def accept(& : ->) : Nil
    @accepting = true
    yield
  ensure
    @accepting = false
  end

  def write(entry : Log::Entry) : Nil
    raise @failure if !@accepting && @refused.any? { |statement| entry.message.starts_with?(statement) }
  end
end
