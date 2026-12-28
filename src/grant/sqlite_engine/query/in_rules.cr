module Grant::SQLiteEngine::Query
  # The facts that decide how SQLite compares a membership test. :nodoc:
  module InRules
    # A leaf, a reference to runtime data, an operator or a function call.
    enum Node : UInt8
      Fixed
      Dependent
      Operator
      Call
    end

    CONSTANT = "Only fixed values and deterministic operations on constants fold before name resolution."
    SEEK     = "A positive membership can fix an available matching key with compatible collation and affinity."
    LOOKUP   = "A scalar membership uses the index collation only when every usable path seeks that term."
    RESTART  = "A prepared statement keeps its plan only with unchanged schema and LIKE registration."

    COROUTINE = "A constant VALUES row extends a coroutine or pairs with a constant row of no affinity."

    # Follows sqlite3MultiValues as each subsequent row arrives.
    # collar: none, internal rule walked in in_rules_spec.cr
    def self.coroutine?(running : Bool, previous_eligible : Bool, constant : Bool) : Bool
      constant && (running || previous_eligible)
    end

    # Tests a syntax node before the parser resolves identifiers.
    # collar: none, internal rule walked in in_rules_spec.cr
    def self.constant?(node : Node, constant_inputs : Bool, stable_function : Bool, replaced_like : Bool) : Bool
      case node
      in .fixed?     then true
      in .dependent? then false
      in .operator?  then constant_inputs
      in .call?      then constant_inputs && stable_function && !replaced_like
      end
    end

    # Tests one column of a candidate key (sqlite3IndexAffinityOk).
    # collar: none, internal rule walked in in_rules_spec.cr
    def self.fixes_key?(negated : Bool, available : Bool, matches : Bool, rowid : Bool, same_collation : Bool,
                        affinity : ExpressionAffinity, column : ExpressionAffinity) : Bool
      return false if negated || !available || !matches
      return true if rowid
      return false unless same_collation
      return true if affinity < ExpressionAffinity::Text
      affinity.text? ? column.text? : column.numeric?
    end

    # Tests the paths for a term whose set and index may compare differently.
    # collar: none, internal rule walked in in_rules_spec.cr
    def self.lookup?(sought : Bool, automatic : Bool, whole_index : Bool, competing_path : Bool) : Bool
      sought && !automatic && !whole_index && !competing_path
    end

    # Tests the saved plan before its next first step.
    # collar: none, internal rule walked in in_rules_spec.cr
    def self.reusable?(same_schema : Bool, prepared_with_like : Bool, registered_like : Bool) : Bool
      same_schema && prepared_with_like == registered_like
    end
  end
end
