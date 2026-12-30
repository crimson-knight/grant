require "../counters"

# :nodoc:
# One step of a decimal counter on a record. It alone decides what the record
# remembers and what its row adds. It reads no record and no database.
struct Grant::Counters::DecimalStep
  # An assigned value that no save has written yet. It may be null.
  record Edit, value : BigDecimal?

  # What memory holds after the step, and the baseline of the next save.
  getter remembered : BigDecimal

  # What the row adds in place of the caller's amount, or nil to add that amount.
  getter difference : BigDecimal?

  # Holds an answer of `.decide`.
  def initialize(@remembered : BigDecimal, @difference : BigDecimal?)
  end

  # Adds *amount* to the pending *edit*, else to the *stored* value, and counts
  # null as zero. The sum is rounded once to the declared *scale*, as the
  # setter rounds. With an edit the row adds the difference from the stored
  # value, so it ends at the edit plus the amount.
  # collar: none, __add_to_attribute calls it. decimal_step_spec.cr walks every kind of input.
  def self.decide(scale : Int32?, stored : BigDecimal?, edit : Edit?, amount : BigDecimal) : self
    start = edit ? edit.value : stored
    sum = (start || BigDecimal.new(0)) + amount
    remembered = scale ? sum.round(scale, mode: :ties_away) : sum
    new(remembered, edit ? remembered - (stored || BigDecimal.new(0)) : nil)
  end
end
