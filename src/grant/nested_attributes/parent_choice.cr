module Grant::NestedAttributes
  # A caller assignment starts a new choice. Replacement forms share a target
  # until the caller assigns again. Only a durable write advances that target.
  # :nodoc:
  class ParentChoice(T)
    getter target : T?
    getter staged : T?

    # Remembers the parent from before the first form, including its absence.
    def initialize(@target : T?)
    end

    # Stages the latest form without promoting an earlier, provisional write.
    def stage(parent : T) : T
      @staged = parent
    end

    # Returns the last caller assignment or committed parent.
    def cancel : T?
      @staged = nil
      @target
    end

    # Releases leave callbacks pending. Rollbacks discard their promotions.
    # The parent row and the owner's foreign key may use different databases.
    def self.saved(choice : self?, parent : T?, row : Grant::Transaction::TransactionState?, owner : Grant::Transaction::TransactionState?, &restore_link : -> Nil) : Nil
      if choice && parent && parent.same?(choice.staged)
        promote = Proc(Nil).new { choice.commit(parent) }
        if row
          row.pending_callbacks << {on_commit: promote, on_rollback: restore_link}
          return if row.same?(owner)
        else
          promote.call
        end
      end
      owner.pending_callbacks << {on_commit: Proc(Nil).new { }, on_rollback: restore_link} if owner
    end

    # Promotes this write in commit order, even under a later staged form.
    protected def commit(parent : T) : Nil
      @target = parent.destroyed? ? nil : parent
    end
  end
end
