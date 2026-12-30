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
  #   before the rollback, and for a savepoint.
  # * #759: `update_only` looks at the owner at the moment of the save. A new
  #   owner gets the child; a stored owner without a child still gets the
  #   present error.
  # * #760: a submission belongs to the record it was given to. `dup` and
  #   `clone` start with an empty list of submitted records; the original keeps
  #   its own. Saving, replacing or emptying one list leaves the other as it was.
  # * #766: a link is the whole foreign key. All of its columns are given, kept
  #   and given back together, and a record belongs to an owner when all match.
  #
  # :nodoc:
  module Ownership
    # Who gave a record its `belongs_to` link last.
    enum Link : UInt8
      # The caller, or the row the record was read from.
      Caller
      # A submission whose parent is not stored yet: the foreign key is empty,
      # or holds the key that was submitted with the parent.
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
    # (#757). *same_key* tells that every key column still holds what the
    # submission left there. Another key came with a rollback, and it counts.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.gives_back?(link : Link, same_key : Bool) : Bool
      link.waiting? && same_key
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

    # True when a finished list that a rollback undid waits for the next save
    # again (#758). A newer submission has taken its place, an empty one too.
    # collar: none, internal decision over plain values. submission_owner_walk_spec.cr checks its every answer.
    def self.waits_again?(newer : Bool, dropped : Bool) : Bool
      !newer && !dropped
    end
  end

  # A `belongs_to` link that a submission changed, with the values of the key
  # columns before it and those that it left.
  #
  # :nodoc:
  class SubmittedLink
    getter link : Ownership::Link
    getter key_before : Array(Grant::Columns::Type)
    getter key_left : Array(Grant::Columns::Type)

    def initialize(@link : Ownership::Link, @key_before = [] of Grant::Columns::Type, @key_left = [] of Grant::Columns::Type)
    end

    # True while the link of before the submission is the one to give back to a
    # record that holds *key* now.
    # collar: none, the generated parent methods alone call this helper. submission_owner_spec.cr covers it.
    def gives_back?(key : Array(Grant::Columns::Type)) : Bool
      Ownership.gives_back?(link, key == key_left)
    end

    # The same key under another answer.
    # collar: none, the generated parent methods alone call this helper. submission_owner_spec.cr covers it.
    def with(link : Ownership::Link) : self
      link == @link ? self : SubmittedLink.new(link, key_before, key_left)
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
