module Grant::NestedAttributes
  # Keeps a submitted record's position and progress together.
  #
  # :nodoc:
  class Entry
    getter attributes : Hash(String, Grant::Columns::Type)
    getter position : UInt32
    getter? stored = false
    # True once a save of the owner began while the owner was new.
    getter? for_new_owner = false

    # Each accepted assignment starts fresh, with independent marks at the submitted positions.
    def self.submission(fields : Array(Hash(String, Grant::Columns::Type))) : Array(Entry)
      fields.map_with_index { |attributes, position| new(attributes, position.to_u32) }
    end

    # The owner releases the entire form when every association is done.
    def self.finished?(submission : Hash(String, Array(Entry))) : Bool
      submission.all? { |_, entries| entries.all?(&.stored?) }
    end

    # Starts a pending record at its original position.
    def initialize(attributes : Hash(String, Grant::Columns::Type), @position : UInt32)
      @attributes = copy_fields(attributes)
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
