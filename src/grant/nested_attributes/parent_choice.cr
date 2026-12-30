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
    # collar: none, generated autosave methods register this callback. See .saved in parent_choice_spec.cr.
    def self.saved(choice : self?, parent : T?, row : Grant::Transaction::TransactionState?, owner : Grant::Transaction::TransactionState?, &restore_link : -> Nil) : Nil
      if choice && (choice.staged.nil? || parent.same?(choice.staged))
        staged = !choice.staged.nil?
        transaction = staged ? row : owner
        promote = Proc(Nil).new { choice.commit(parent, staged) }
        if transaction
          transaction.pending_callbacks << {on_commit: promote, on_rollback: restore_link}
          return if transaction.same?(owner)
        else
          promote.call
        end
      end
      owner.pending_callbacks << {on_commit: Proc(Nil).new { }, on_rollback: restore_link} if owner
    end

    # Promotes this write in commit order, even under a later staged form.
    # collar: none, only the commit callback promotes a choice. See .saved in parent_choice_spec.cr.
    protected def commit(parent : T?, staged : Bool) : Nil
      # Saving again after [] can restore the old link. If both links refer
      # to the same row, keep the fields of the last actual parent write.
      return if !staged && @target.try(&.primary_key_value) == parent.try(&.primary_key_value)
      @target = parent.try(&.destroyed?) ? nil : parent
    end
  end
end
