module Grant::NestedAttributes
  # When a submitted record belongs to which owner, and until when. The code
  # that `accepts_nested_attributes_for` generates asks these rules, and
  # submission_owner_walk_spec.cr walks them against a plain list of who
  # submitted what.
  #
  # * #757: `reset_pub` drops the submitted publisher and gives the book back
  #   the link it had before the submission. A link the caller set after the
  #   submission stays as the caller set it. A book without a publisher still
  #   has none.
  # * #758: after a rollback, the next save stores the newest submitted edit,
  #   once. It holds for an edit that was only submitted, for one that was saved
  #   before the rollback, and for a savepoint. A list that edits a child which a
  #   submission created in the rolled back part continues all the lists from
  #   that one on. Any other list takes the place of those before it.
  # * #759: `update_only` looks at the owner at the moment of the save. A new
  #   owner gets the child; a stored owner without a child still gets the
  #   present error.
  # * #760: a submission belongs to the record it was given to. `dup` and
  #   `clone` start with an empty list of submitted records; the original keeps
  #   its own. Saving, replacing or emptying one list leaves the other as it was.
  #
  # :nodoc:
  module Ownership
    # Who gave a record its `belongs_to` link last.
    enum Link : UInt8
      # The caller, or the row the record was read from.
      Caller
      # A submission whose parent is not stored yet. The foreign key is the one
      # that the submission left: none, or the key that the app gave the parent.
      Waiting
      # A submission whose parent the record's own save stored.
      Stored
      # Nobody since a reset dropped the submission.
      Dropped
    end

    # What a rolled back save leaves of the submission it had stored.
    enum Outcome : UInt8
      # The submitted parent waits for the next save again.
      Submission
      # The record has the link of before the submission.
      Before
      # The parent that the caller gave since stays.
      Given
    end

    # The link after a submission. One that *displaced* the parent of before
    # waits; an edit of the parent that is there already changes no link.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.after_submission(link : Link, displaced : Bool) : Link
      return Link::Waiting if displaced
      link.dropped? ? Link::Caller : link
    end

    # The link after the record's own save.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.after_save(link : Link) : Link
      link.waiting? ? Link::Stored : link
    end

    # True while the link of before the submission is the one to give back
    # (#757). Any key but the submitted one came from the caller or with a
    # rollback, and it counts.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.gives_back?(link : Link, has_submitted_key : Bool) : Bool
      link.waiting? && has_submitted_key
    end

    # What a rollback leaves of a submission that waited before the save.
    # *holds_submitted* tells that the record still holds the submitted parent,
    # *loaded* that it holds another answer, a parent or none.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.after_rollback(link : Link, holds_submitted : Bool, loaded : Bool) : Outcome
      return Outcome::Before if link.dropped?
      return Outcome::Submission if holds_submitted || !link.caller?
      loaded ? Outcome::Given : Outcome::Before
    end

    # True when `update_only` looks for a child that is there (#759).
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.updates_only?(update_only : Bool, for_new_owner : Bool) : Bool
      update_only && !for_new_owner
    end

    # Which child of its owner a submitted entry stands for.
    enum Target : UInt8
      # A new one.
      Another
      # The one whose key was submitted.
      Named
      # The first one: `update_only` on a list.
      First
      # The one there is: `update_only` on a `has_one`.
      Only
    end

    # The child that an entry stands for.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.target(names_a_key : Bool, update_only : Bool, one_child : Bool) : Target
      return Target::Named if names_a_key
      return Target::Another unless update_only
      one_child ? Target::Only : Target::First
    end

    # The first of the lists that wait again after a rollback; those after it
    # wait too, joined (#758). *created_in* tells for each list, the oldest one
    # first, the first list before it that created a child which this one edits.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.first_list_kept(created_in : Array(UInt32?)) : UInt32
      first = created_in.size.to_u32 - 1_u32
      created_in.reverse_each.with_index(1) do |created, from_the_end|
        break if created_in.size.to_u32 - from_the_end.to_u32 < first
        first = created if created && created < first
      end
      first
    end

    # True when `_destroy` without a key takes away the child that is there. A
    # child that a rollback took back is gone already.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.removes_current?(update_only : Bool, continues : Bool) : Bool
      update_only && !continues
    end
  end

  # A `belongs_to` link that a submission changed, with the key of before it.
  #
  # :nodoc:
  class SubmittedLink
    getter link : Ownership::Link
    getter key_before : Grant::Columns::Type
    # The foreign key that the submission left. It is there before the save when
    # the app gives the parent its key, and none when the database gives it.
    property key_submitted : Grant::Columns::Type
    # The primary key of the row that the record's own save stored for the parent.
    property parent_row : Grant::Columns::Type = nil

    def initialize(@link : Ownership::Link, @key_before : Grant::Columns::Type = nil, @key_submitted : Grant::Columns::Type = nil)
    end

    # The same key under another answer.
    # collar: none, the generated parent methods alone call this helper. submission_owner_spec.cr covers it.
    def with(link : Ownership::Link) : self
      link == @link ? self : SubmittedLink.new(link, key_before, key_submitted)
    end
  end

  # What a record knows of the owner that it was submitted to.
  #
  # :nodoc:
  class SubmittedState
    # Foreign keys that the owner fills in when it is stored.
    getter owner_foreign_keys_to_skip = [] of String

    # The fields submitted to this record since the open transaction began. A
    # rollback puts the columns back to an earlier moment; the edits submitted
    # since that moment are then set again, in their order (#758).
    getter edits = [] of Hash(String, Grant::Columns::Type)
    # How many of them came before the last save of this record.
    property saved_edits = 0_u32

    # The lists of children, by association, that the rollback under way brought
    # back so far, the oldest one first. Each child has all its edits.
    getter returned = {} of String => Array(Array(Array(Entry)))
    # The form of the first of those lists.
    @forms = {} of String => Entry?
    @rollback : {Grant::Transaction::TransactionState?, UInt32}? = nil

    # Adds a stored entry in front of the lists that this rollback brought back,
    # or an empty list without one, and gives them all. The list of now is the
    # last one. The entries of one form stay one list.
    #
    # collar: none, a rollback alone calls this helper. submission_owner_walk_spec.cr checks one and two of them.
    def return_to_owner(name : String, stored : Entry?, now : Array(Entry)?) : Array(Array(Array(Entry)))
      # The actions of one rollback see the same transaction with the same
      # number of actions left: a savepoint takes its own off the list first.
      state = Grant::Transaction.current_state?
      rollback = {state, state ? state.list_of_record_rollback_actions.size.to_u32 : 0_u32}
      returned.clear unless rollback == @rollback
      @rollback = rollback
      unless lists = returned[name]?
        lists = returned[name] = now ? [now.map(&.edits)] : [] of Array(Array(Entry))
        @forms[name] = now.try(&.first?).try(&.form)
      end
      unless stored
        @forms[name] = nil
        return lists.unshift([] of Array(Entry))
      end
      return lists if lists.any?(&.any?(&.last.same?(stored)))
      if @forms[name]?.try(&.same?(stored.form))
        lists.first.unshift(stored.edits)
      else
        lists.unshift([stored.edits])
        @forms[name] = stored.form
      end
      lists
    end

    # Outside a transaction there is nothing to set again.
    #
    # collar: none, the submission alone calls this helper. submission_owner_walk_spec.cr covers it.
    def forget_edits : Nil
      edits.clear
      @saved_edits = 0_u32
    end

    # The next rollback starts anew.
    #
    # collar: none, the owner alone calls this helper when it enlists an entry. submission_owner_walk_spec.cr covers it.
    def forget_returned : Nil
      returned.clear
    end
  end
end
