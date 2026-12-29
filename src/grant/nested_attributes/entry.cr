module Grant::NestedAttributes
  # Keeps a submitted record's position and progress together.
  #
  # :nodoc:
  class Entry
    getter attributes : Hash(String, Grant::Columns::Type)
    getter position : UInt32
    getter? stored = false

    # Starts a pending record at its original position.
    def initialize(@attributes : Hash(String, Grant::Columns::Type), @position : UInt32)
    end

    # Marks this entry until its write rolls back, even if the form is replaced.
    #
    # collar: none, generated save methods call this internal helper. entry_spec.cr checks commit and rollback.
    def mark_stored(state : Grant::Transaction::TransactionState?) : Nil
      @stored = true
      state.list_of_record_rollback_actions << Proc(Nil).new { @stored = false } if state
    end

    # Copies the fields still visible to the caller.
    #
    # collar: none, generated readers call this internal helper. entry_spec.cr checks pending and stored entries.
    def pending_copy : Hash(String, Grant::Columns::Type)?
      attributes.dup unless stored?
    end
  end
end
