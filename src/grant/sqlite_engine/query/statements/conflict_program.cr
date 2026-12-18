module Grant::SQLiteEngine::Query
  # One program sqlite3GenerateConstraintChecks codes for an INSERT's
  # constraint: an upsert DO UPDATE assigning *list_of_changed*, or the
  # REPLACE delete of the conflicting row. `ForeignKeyPreparation#insert`
  # prepares each in the order C codes them.
  record ConflictProgram, kind : ConflictProgram::Kind, list_of_changed : Array(Int32) do
    # Which program C codes for the constraint.
    enum Kind : UInt8
      # The upsert clause's DO UPDATE (sqlite3UpsertDoUpdate).
      UpsertUpdate
      # The REPLACE delete of the row the new one conflicts with.
      ReplaceDelete
    end

    # The REPLACE delete, which assigns no column.
    def self.replace_delete : ConflictProgram
      new(Kind::ReplaceDelete, [] of Int32)
    end

    # The DO UPDATE of an upsert clause, assigning *list_of_changed* (the
    # table's positions, -1 for the rowid).
    def self.upsert_update(list_of_changed : Array(Int32)) : ConflictProgram
      new(Kind::UpsertUpdate, list_of_changed)
    end
  end
end
