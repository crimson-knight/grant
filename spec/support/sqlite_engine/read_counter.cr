# Counts what the cursors of Grant's own SQLite engine read: one for each entry
# of an index and each row of a table that a cursor moves to. The rows that an
# index leads to are among them, which the progress handler does not tell.
module SQLiteReadCounter
  class_getter count = 0_u64
  # A move can be made of others, such as a seek that starts a scan: one read.
  @@moving = false

  # The reads of the cursors while the block runs.
  def self.reads(&) : UInt64
    before = count
    yield
    count - before
  end

  # Runs one move of a cursor, which answers whether it stands on something.
  def self.move(& : -> Bool) : Bool
    return yield if @@moving
    @@moving = true
    begin
      yield.tap { |moved| @@count += 1 if moved }
    ensure
      @@moving = false
    end
  end
end

module Grant::SQLiteEngine::Query
  class TableCursor
    def first : Bool
      SQLiteReadCounter.move { previous_def }
    end

    def seek(rowid : Int64) : Bool
      SQLiteReadCounter.move { previous_def }
    end

    def advance : Bool
      SQLiteReadCounter.move { previous_def }
    end
  end

  class IndexCursor
    def first : Bool
      SQLiteReadCounter.move { previous_def }
    end

    def seek(probe : Array(Value), strict : Bool = false, current_below : Bool = false) : Bool
      SQLiteReadCounter.move { previous_def }
    end

    def advance : Bool
      SQLiteReadCounter.move { previous_def }
    end
  end
end
