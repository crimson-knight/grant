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
  #   before the rollback, and for a savepoint. A list that names a child of the
  #   list before it continues that list; any other list replaces it.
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
      # A submission whose parent is not stored yet: the foreign key is empty.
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

    # The link after a submission. One that leaves the record without a key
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
    # (#757). A key that is there again came with a rollback, and it counts.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.gives_back?(link : Link, has_key : Bool) : Bool
      link.waiting? && !has_key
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

    # What a rollback makes of a list whose rows it took back.
    enum ListOutcome : UInt8
      # The list waits for the next save again.
      Waits
      # It waits together with the newer list, which edits its children.
      Continued
      # The newer list, an empty one too, or a reset took its place.
      Replaced
    end

    # What a rollback makes of a stored list (#758). *newer* tells that another
    # list was submitted since, *names_its_child* that this one stands for a
    # child of the stored list.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.list_after_rollback(newer : Bool, dropped : Bool, names_its_child : Bool) : ListOutcome
      return ListOutcome::Replaced if dropped
      return ListOutcome::Waits unless newer
      names_its_child ? ListOutcome::Continued : ListOutcome::Replaced
    end

    # True when `_destroy` without a key takes away the child that is there. A
    # child that a rollback took back is gone already.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.removes_current?(update_only : Bool, for_new_owner : Bool, continues : Bool) : Bool
      update_only && !(for_new_owner && continues)
    end
  end

  # A `belongs_to` link that a submission changed, with the key of before it.
  #
  # :nodoc:
  class SubmittedLink
    getter link : Ownership::Link
    getter key_before : Grant::Columns::Type

    def initialize(@link : Ownership::Link, @key_before : Grant::Columns::Type = nil)
    end

    # The same key under another answer.
    # collar: none, the generated parent methods alone call this helper. submission_owner_spec.cr covers it.
    def with(link : Ownership::Link) : self
      link == @link ? self : SubmittedLink.new(link, key_before)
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
  end
end
