module Grant::NestedAttributes
  # Keeps a submitted record's position and progress together.
  #
  # :nodoc:
  class Entry
    getter position : UInt32
    getter? stored = false
    # The child that this entry stands for.
    getter target : Ownership::Target = Ownership::Target::Another
    # The key of the row that this entry wrote last.
    getter row : String?
    # True when this entry created that row.
    getter? created = false
    # True when this entry took the row away.
    getter? removed = false
    # True once the transaction that this entry was submitted in rolled back,
    # so the row that it names may have gone with it.
    getter? may_have_lost_row = false
    # The own fields, as submitted.
    @attributes : Hash(String, Grant::Columns::Type)
    # The entries before this one, the oldest first, whose child it edits after a
    # rollback. Their fields are written with these (#758).
    @earlier : Array(Entry)?
    @for_new_owner = false
    # The first entry of the list that this one belongs to.
    getter form : Entry { self }
    protected setter form

    # Each accepted assignment starts fresh, with independent marks at the submitted positions.
    def self.submission(fields : Array(Hash(String, Grant::Columns::Type))) : Array(Entry)
      list = fields.map_with_index { |attributes, position| new(attributes, position.to_u32) }
      list.each(&.form = list.first)
      list
    end

    # The owner releases the entire form when every association is done.
    def self.finished?(submission : Hash(String, Array(Entry))) : Bool
      submission.all? { |_, entries| entries.all?(&.stored?) }
    end

    # The list that waits after a rollback took the rows of *lists* back. The
    # last one is the newest. Each child stays in the place where it was
    # submitted first, and its newest entry has the fields of all its *edits*.
    #
    # collar: none, a rollback alone calls this helper. entry_spec.cr checks its answers.
    def self.joined(lists : Array(Array(Array(Entry)))) : Array(Entry)
      created_in = lists.map_with_index do |list, place|
        list.compact_map { |edits| edits.last.created_in(lists[0...place]) unless edits.any?(&.created?) }.min?
      end
      first = Ownership.first_list_kept(created_in)
      # Entries come back in the order in which they were stored. One that was
      # refused at first was stored after its neighbors.
      waiting = lists[first..].map(&.sort_by(&.last.position))
      return waiting.first.map { |edits| edits.last.after(edits[0...-1]) } if waiting.size == 1
      children = [] of Array(Entry)
      waiting.each do |list|
        list.each do |edits|
          place = edits.last.place_in(children) unless edits.any?(&.created?)
          place ? (children[place] += edits) : children << edits
        end
      end
      form = children.first.last
      children.map_with_index { |edits, position| edits.last.after(edits[0...-1], position.to_u32, form) }
    end

    # Starts a pending record at its original position.
    def initialize(attributes : Hash(String, Grant::Columns::Type), @position : UInt32)
      @attributes = copy_fields(attributes)
    end

    # The fields to write: the own ones, over those of the entries before it.
    #
    # collar: none, the generated save and the readers call it. entry_spec.cr checks the joined fields.
    def attributes : Hash(String, Grant::Columns::Type)
      return @attributes unless earlier = @earlier
      fields = earlier.reduce({} of String => Grant::Columns::Type) { |all, entry| all.merge!(entry.@attributes) }.merge!(@attributes)
      fields.delete("id") if continues?
      fields
    end

    # The entries of this child, the oldest first and this one last.
    #
    # collar: none, a rollback alone calls this helper. submission_owner_walk_spec.cr covers it.
    def edits : Array(Entry)
      (@earlier || [] of Entry) + [self]
    end

    # True while this entry edits a child whose row a rollback took back.
    #
    # collar: none, an internal answer for the generated save. entry_spec.cr checks both.
    def continues? : Bool
      @earlier.try(&.any?(&.created?)) || false
    end

    # True once a save of the owner began while the owner was new.
    #
    # collar: none, an internal answer for the generated save. submission_owner_walk_spec.cr covers it.
    def for_new_owner? : Bool
      @for_new_owner || @earlier.try(&.any?(&.for_new_owner?)) || false
    end

    # Notes the row that a write stored.
    #
    # collar: none, the generated save alone calls this helper. submission_owner_walk_spec.cr covers it.
    def wrote(row : Grant::Columns::Type, created : Bool) : Nil
      @row, @created = row.to_s, created
    end

    # Notes the row that a write took away.
    #
    # collar: none, the generated save alone calls this helper. "removed" in submission_owner_spec.cr covers it.
    def took_away(row : Grant::Columns::Type) : Nil
      @row, @removed = row.to_s, true
    end

    # Notes the child that this entry stands for.
    #
    # collar: none, the generated setter alone calls this helper. submission_owner_walk_spec.cr checks the decision.
    def aim(update_only : Bool, one_child : Bool) : Nil
      @target = Ownership.target(!submitted_key.nil?, update_only, one_child)
    end

    # collar: none, a rollback alone calls this helper. "an edit of a child that is gone" in submission_owner_spec.cr covers it.
    def suspect_lost_row : Nil
      @may_have_lost_row = true
    end

    # Puts the entries of the same child before this one.
    #
    # collar: none, `joined` alone calls it. entry_spec.cr covers it.
    protected def after(earlier : Array(Entry)) : self
      @earlier = earlier.empty? ? nil : earlier
      self
    end

    # Does the same at the *position* of the child in a joined list.
    protected def after(earlier : Array(Entry), @position : UInt32, @form : Entry) : self
      after(earlier)
    end

    # The last of *lists* that created the child this entry stands for.
    protected def created_in(lists : Array(Array(Array(Entry)))) : UInt32?
      lists.rindex { |list| place_in(list.select(&.any?(&.created?))) }.try(&.to_u32)
    end

    # The place of the child that this entry stands for, unless it was removed.
    #
    # collar: none, `joined` alone calls it. entry_spec.cr covers it.
    protected def place_in(children : Array(Array(Entry))) : UInt32?
      if key = row || submitted_key
        return children.rindex { |edits| edits.last.row_or_key == key && !edits.last.removed? }.try(&.to_u32)
      end
      case target
      in .another?, .named? then nil
      in .first?            then children.index { |edits| !edits.last.removed? }.try(&.to_u32)
      in .only?             then children.rindex { |edits| !edits.last.removed? }.try(&.to_u32)
      end
    end

    # The key of the child that this entry stands for, if one is known.
    #
    # collar: none, `place_in` alone calls it. entry_spec.cr covers it.
    protected def row_or_key : String?
      row || submitted_key
    end

    # The key that was submitted with the fields. A blank one names nothing.
    protected def submitted_key : String?
      @attributes["id"]?.try(&.to_s).presence
    end

    # Marks this entry until its write rolls back, even if the form is replaced.
    #
    # collar: none, generated save methods call this internal helper. entry_spec.cr checks commit and rollback.
    def mark_stored(rollback_actions : Array(Proc(Nil))?) : Nil
      return if stored?
      @stored = true
      # A rollback undoes only the mark that this write set.
      rollback_actions << Proc(Nil).new { @stored = false } if rollback_actions
    end

    # Lets `update_only` create this record: the owner is new at its save, so
    # there is no record to update (#759).
    #
    # collar: none, the generated owner alone calls this helper. "update_only" in submission_owner_spec.cr covers it.
    def give_to_new_owner : Nil
      @for_new_owner = true
    end

    # Copies the fields still visible to the caller.
    #
    # collar: none, generated readers call this internal helper. entry_spec.cr checks pending and stored entries.
    def pending_copy : Hash(String, Grant::Columns::Type)?
      copy_fields(attributes) unless stored?
    end

    # Gives a record its own values, keeping form controls in the submission.
    def assignable : Hash(String, Grant::Columns::Type)
      fields = copy_fields(attributes)
      fields.delete("id")
      fields.delete("_destroy")
      fields
    end

    {% if Grant::BIG_DECIMAL_SUPPORT %}
      private alias Decimal = BigDecimal | Grant::Decimal128
    {% else %}
      private alias Decimal = Grant::Decimal128
    {% end %}

    private alias Scalar = String | Bool | Int8 | Int16 | Int32 | Int64 | Float32 | Float64 | UUID | Time | Decimal | Grant::Money | Grant::StoredDecimal

    # A column added to the union must choose its copy behavior here.
    # collar: none, the constructor and generated readers share this helper. entry_spec.cr checks bytes and the field boundary.
    private def copy_fields(fields : Hash(String, Grant::Columns::Type)) : Hash(String, Grant::Columns::Type)
      fields.transform_values do |value|
        case value
        in Array(Grant::Decimal128), Array(UUID), Bytes then value.dup
        in Array                                        then value.clone
        in Nil, Scalar                                  then value
        end
      end
    end
  end
end
