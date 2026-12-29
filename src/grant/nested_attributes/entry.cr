module Grant::NestedAttributes
  # Keeps a submitted record's position and progress together.
  #
  # :nodoc:
  class Entry
    getter attributes : Hash(String, Grant::Columns::Type)
    getter position : UInt32
    getter? stored = false

    # Starts a pending record at its original position.
    def initialize(attributes : Hash(String, Grant::Columns::Type), @position : UInt32)
      @attributes = copy_fields(attributes)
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
