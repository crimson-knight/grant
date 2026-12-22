module Grant::SQLiteEngine::Query
  # Which index forms an earlier Grant release filled with other entries than
  # this one computes. `EarlierIndexEntries` compares every index of such a
  # form with its table's rows: each key is computed again (VIRTUAL columns
  # included), and each row's place under a partial index's WHERE too, so a
  # form needs only to be named here.
  module EarlierIndexForms
    # Whether the index *layout* of *table* is of such a form. An automatic
    # index (UNIQUE in CREATE TABLE) has no SQL of its own, and an index on a
    # generated column shows its expression only in the table's definition.
    # Asked for each index of a table that `may_hold_one?` lets through, when
    # the schema is read.
    # collar: none, a yes or no without bounds; earlier_index_entries_spec.cr covers it
    def self.changed_form?(table : WriteTable, layout : IndexLayout) : Bool
      # `(email COLLATE NOCASE)` and `'email'`: Grant 0.27.0 through 0.32.1
      # read them as an expression and a text (#428, #455).
      layout.read_otherwise_before?
    end

    # A quick look at a CREATE TABLE and the CREATE INDEX of one of its
    # indexes (nil for an automatic one), false only when no form can match,
    # so the layouts of other tables are not built.
    # collar: none, a text search without bounds; earlier_index_entries_spec.cr covers it
    def self.may_hold_one?(table_sql : String, index_sql : String?) : Bool
      return false unless index_sql
      index_sql.includes?('\'') || index_sql.matches?(/collate/i)
    end
  end
end
