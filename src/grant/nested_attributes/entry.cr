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
    property row : String?
    # True once the transaction that this entry was submitted in rolled back,
    # so the row that it names may have gone with it.
    getter? may_have_lost_row = false
    # The entry of an earlier list that this one edits. While that one is not
    # stored, its fields are written with these (#758).
    @earlier : Entry?
    @for_new_owner = false

    # Each accepted assignment starts fresh, with independent marks at the submitted positions.
    def self.submission(fields : Array(Hash(String, Grant::Columns::Type))) : Array(Entry)
      fields.map_with_index { |attributes, position| new(attributes, position.to_u32) }
    end

    # The owner releases the entire form when every association is done.
    def self.finished?(submission : Hash(String, Array(Entry))) : Bool
      submission.all? { |_, entries| entries.all?(&.stored?) }
    end

    # Puts the entries of a *newer* list in the place of the *stored* entries
    # that they edit, and the others after them. Gives nil when *newer* edits
    # none of them. No answer depends on `stored?`: a rollback that takes the
    # marks back is still on its way.
    #
    # collar: none, a rollback alone calls this helper. entry_spec.cr checks its answers.
    def self.continued(stored : Array(Entry), newer : Array(Entry)) : Array(Entry)?
      list = stored.dup
      added = [] of Entry
      newer.each do |entry|
        if place = entry.first_edit.place_in(stored)
          entry.first_edit.edit(list[place])
          list[place] = entry
        else
          added << entry
        end
      end
      return if added.size == newer.size
      list.concat(added)
      list.each_with_index { |entry, position| entry.move_to(position.to_u32) }
      list
    end

    # Starts a pending record at its original position.
    def initialize(attributes : Hash(String, Grant::Columns::Type), @position : UInt32)
      @attributes = copy_fields(attributes)
    end

    # The fields to write: the own ones, over those of the entry that this one
    # edits when a rollback took the row of that entry back.
    def attributes : Hash(String, Grant::Columns::Type)
      return @attributes unless earlier = lost_entry
      earlier.attributes.merge(@attributes.reject("id"))
    end

    # True while this entry edits another one whose row a rollback took back.
    def continues? : Bool
      !lost_entry.nil?
    end

    # True once a save of the owner began while the owner was new.
    def for_new_owner? : Bool
      @for_new_owner || lost_entry.try(&.for_new_owner?) || false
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

    # The oldest entry of the edits that end with this one.
    protected def first_edit : Entry
      entry = self
      while earlier = entry.@earlier
        entry = earlier
      end
      entry
    end

    protected def edit(@earlier : Entry) : Nil
    end

    protected def move_to(@position : UInt32) : Nil
    end

    # The last of *entries* that wrote the child this entry stands for.
    protected def place_in(entries : Array(Entry)) : UInt32?
      wanted = case target
               in .another? then nil
               in .named?   then submitted_key
               in .first?   then row || entries.find(&.submitted_key.nil?).try(&.row)
               in .only?    then row || entries.reverse_each.find(&.row).try(&.row)
               end
      entries.rindex { |entry| entry.row == wanted }.try(&.to_u32) if wanted
    end

    # The key that was submitted with the fields. A blank one names nothing.
    protected def submitted_key : String?
      @attributes["id"]?.try(&.to_s).presence
    end

    private def lost_entry : Entry?
      earlier = @earlier
      earlier unless earlier.nil? || earlier.stored?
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
