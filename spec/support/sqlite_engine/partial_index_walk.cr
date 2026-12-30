require "../../../src/grant/sqlite_engine"
require "./reference_library"
require "./sql_oracle"

# The one declaration of what Grant's SQLite engine answers to INDEXED BY a
# partial index: the facts of the statement and the index, the rules in plain
# words, the moves from one statement to the next, and the walk through every
# statement the moves reach.
module PartialIndexWalk
  # ---------------------------------------------------------------- facts

  # The three answers, from the weakest to the strongest.
  enum Answer : UInt8
    # No condition proves the WHERE of the index, so the statement is refused.
    Refused
    # The rules do not settle it. Grant runs the statement.
    Open
    # A condition proves the WHERE of the index, so the statement runs.
    Proved
  end

  enum Column : UInt8
    Key
    Other
    OtherTable

    def to_s(io : IO) : Nil
      io << {"t.k", "t.b", "u.k"}[value]
    end
  end

  enum Operator : UInt8
    Equal
    NotEqual
    Greater
    GreaterOrEqual
    Is
    IsNot

    def to_s(io : IO) : Nil
      io << {"=", "<>", ">", ">=", "IS", "IS NOT"}[value]
    end
  end

  enum Operand : UInt8
    Five
    Six
    Empty

    def to_s(io : IO) : Nil
      io << {"5", "6", "NULL"}[value]
    end
  end

  # One comparison: `t.k >= 5`, `t.k IS NULL`.
  record Comparison, column : Column, operator : Operator, operand : Operand do
    def to_s(io : IO) : Nil
      io << column << ' ' << operator << ' ' << operand
    end
  end

  KEY_IS_FIVE = Comparison.new(:key, :equal, :five)

  # The WHERE of the index.
  enum IndexTerm : UInt8
    NotEmpty
    IsEmpty
    IsFive
    IsNotFive
    FromFive
    FiveOrSix
    FromFiveWithOther
    IsTrue
    InList

    def sql : String
      case self
      in .not_empty?            then "k IS NOT NULL"
      in .is_empty?             then "k IS NULL"
      in .is_five?              then "k = 5"
      in .is_not_five?          then "k <> 5"
      in .from_five?            then "k >= 5"
      in .five_or_six?          then "k = 5 OR k = 6"
      in .from_five_with_other? then "k >= 5 AND b = 5"
      in .is_true?              then "k"
      in .in_list?              then "k IN (5, 6)"
      end
    end

    # The comparisons joined by OR in each AND term; an empty list for a
    # term that is no comparison.
    def list_of_parts : Array(Array(Comparison))
      case self
      in .not_empty?            then [[Comparison.new(:key, :is_not, :empty)]]
      in .is_empty?             then [[Comparison.new(:key, :is, :empty)]]
      in .is_five?              then [[KEY_IS_FIVE]]
      in .is_not_five?          then [[Comparison.new(:key, :not_equal, :five)]]
      in .from_five?            then [[Comparison.new(:key, :greater_or_equal, :five)]]
      in .five_or_six?          then [[KEY_IS_FIVE, Comparison.new(:key, :equal, :six)]]
      in .from_five_with_other? then [[Comparison.new(:key, :greater_or_equal, :five)], [Comparison.new(:other, :equal, :five)]]
      in .is_true?, .in_list?   then [[] of Comparison]
      end
    end
  end

  # What the statement makes of its comparisons.
  enum Form : UInt8
    Alone
    Both
    Either
    Between
    OneOf
    NoneOf
    Negated
    Iif
    StartsWithALetter
    EndsWithALetter

    def two_comparisons? : Bool
      both? || either?
    end

    # The form says by itself how the column is compared.
    def of_a_column? : Bool
      between? || one_of? || none_of? || starts_with_a_letter? || ends_with_a_letter?
    end
  end

  # The statement and the clause its condition stands in.
  enum Place : UInt8
    SelectWhere
    InnerOn
    OuterOn
    OuterOnOfOtherTable
    UpdateWhere
    DeleteWhere
    Subquery
    FilteredSubquery
    WithHaving
    SelectAll
    CountAll
    UpdateAll
    DeleteAll

    def condition? : Bool
      self < SelectAll
    end
  end

  record Statement, index : IndexTerm, place : Place, form : Form, first : Comparison, second : Comparison do
    # A fact the statement does not have is set back, so that every
    # statement is one value.
    def settled : Statement
      return copy_with(form: Form::Alone, first: KEY_IS_FIVE, second: KEY_IS_FIVE) unless place.condition?
      copy_with(
        first: form.of_a_column? ? Comparison.new(column(first), :equal, :five) : settled(first),
        second: form.two_comparisons? ? settled(second) : KEY_IS_FIVE,
      )
    end

    private def settled(comparison : Comparison) : Comparison
      operand = form.two_comparisons? && comparison.operand.empty? ? Operand::Five : comparison.operand
      Comparison.new(column(comparison), comparison.operator, operand)
    end

    private def column(comparison : Comparison) : Column
      comparison.column.other_table? && place.delete_where? ? Column::Key : comparison.column
    end

    def to_s(io : IO) : Nil
      hinted = "t INDEXED BY #{index.to_s.underscore}"
      case place
      in .select_where?            then io << "SELECT t.b FROM #{hinted}, u WHERE " << condition
      in .inner_on?                then io << "SELECT t.b FROM u JOIN #{hinted} ON " << condition
      in .outer_on?                then io << "SELECT t.b FROM u LEFT JOIN #{hinted} ON " << condition
      in .outer_on_of_other_table? then io << "SELECT t.b FROM #{hinted} LEFT JOIN u ON " << condition
      in .update_where?            then io << "UPDATE #{hinted} SET b = 1 FROM u WHERE " << condition
      in .delete_where?            then io << "DELETE FROM #{hinted} WHERE " << condition
      in .subquery?                then io << "SELECT * FROM (SELECT t.k, t.b FROM #{hinted}, u WHERE " << condition << ")"
      in .filtered_subquery?       then io << "SELECT * FROM (SELECT t.k, t.b FROM #{hinted}, u WHERE " << condition << ") WHERE k >= 5"
      in .with_having?             then io << "SELECT t.k FROM #{hinted}, u WHERE " << condition << " GROUP BY t.k HAVING t.k >= 5"
      in .select_all?              then io << "SELECT b FROM #{hinted}"
      in .count_all?               then io << "SELECT count(*) FROM #{hinted}"
      in .update_all?              then io << "UPDATE #{hinted} SET b = 1"
      in .delete_all?              then io << "DELETE FROM #{hinted}"
      end
    end

    def condition : String
      case form
      in .alone?                then first.to_s
      in .both?                 then "#{first} AND #{second}"
      in .either?               then "(#{first} OR #{second})"
      in .between?              then "#{first.column} BETWEEN 5 AND 6"
      in .one_of?               then "#{first.column} IN (5, 6)"
      in .none_of?              then "#{first.column} NOT IN (5, 6)"
      in .negated?              then "NOT (#{first})"
      in .iif?                  then "iif(#{first}, 1, 0)"
      in .starts_with_a_letter? then "#{first.column} LIKE 'a%'"
      in .ends_with_a_letter?   then "#{first.column} LIKE '%a'"
      end
    end
  end

  # ---------------------------------------------------------------- rules

  enum Rule : UInt8
    ReadsNoIndex
    LimitsTheRows
    MayGetACondition
    NamesTheColumn
    ProvesEveryPart
    RepeatsTheComparison
    CannotHoldForEmpty
    HoldsInBothArms
    MayJoinInAnOr
    IsTwoBounds
    StaysOpen

    def sentence : String
      case self
      in .reads_no_index?         then "A DELETE or a count of the whole table reads no index, so the statement runs."
      in .limits_the_rows?        then "The ON of an outer join that adds another table does not limit the rows of this one."
      in .may_get_a_condition?    then "A query with a HAVING, or read by a query with a condition, is left open."
      in .names_the_column?       then "A condition proves nothing about a column it does not read."
      in .proves_every_part?      then "Every AND part of the index's WHERE needs a proof."
      in .repeats_the_comparison? then "A comparison is proved by the same operator with the same value."
      in .cannot_hold_for_empty?  then "`k IS NOT NULL` is proved by every comparison of k but IS and IS NOT."
      in .holds_in_both_arms?     then "An OR needs both of its arms to prove the part."
      in .may_join_in_an_or?      then "Inside an OR, another operator with the same value is left open."
      in .is_two_bounds?          then "A BETWEEN counts as its two bounds."
      in .stays_open?             then "Any other form that reads the column is left open."
      end
    end
  end

  # The answer by the rules without *broken*.
  struct Expectation
    def initialize(@broken : Rule? = nil)
    end

    def answer(statement : Statement) : Answer
      place = statement.place
      return holds?(Rule::ReadsNoIndex) ? Answer::Proved : Answer::Refused if place.count_all? || place.delete_all?
      return Answer::Refused unless place.condition?
      return Answer::Refused if place.outer_on_of_other_table? && holds?(Rule::LimitsTheRows)
      found = proof_of_all_parts(statement)
      if holds?(Rule::MayGetACondition) && (place.filtered_subquery? || place.with_having?)
        found = {found, Answer::Open}.max
      end
      found
    end

    private def holds?(rule : Rule) : Bool
      rule != @broken
    end

    private def proof_of_all_parts(statement : Statement) : Answer
      list = statement.index.list_of_parts.map { |part| proof(statement, part) }
      holds?(Rule::ProvesEveryPart) ? list.min : list.max
    end

    private def proof(statement : Statement, part : Array(Comparison)) : Answer
      first, second = statement.first, statement.second
      case statement.form
      in .alone?
        by_comparison(first, part, statement.index)
      in .both?
        {by_comparison(first, part, statement.index), by_comparison(second, part, statement.index)}.max
      in .either?
        arms = {first, second}.map { |arm| by_comparison(arm, part, statement.index, inside_or: true) }
        holds?(Rule::HoldsInBothArms) ? arms.min : arms.max
      in .between?
        return stays_open(first, part) unless holds?(Rule::IsTwoBounds)
        # The upper bound repeats no comparison of any index.
        by_comparison(Comparison.new(first.column, :greater_or_equal, :five), part, statement.index)
      in .one_of?, .none_of?
        return Answer::Refused unless reads?(first, part)
        return Answer::Proved if statement.index.not_empty? && holds?(Rule::CannotHoldForEmpty)
        statement.index.in_list? ? stays_open(first, part) : Answer::Refused
      in .negated?, .iif?, .starts_with_a_letter?, .ends_with_a_letter?
        stays_open(first, part)
      end
    end

    private def by_comparison(comparison : Comparison, part : Array(Comparison), index : IndexTerm, inside_or : Bool = false) : Answer
      return Answer::Refused unless reads?(comparison, part)
      found = Answer::Refused
      found = stays_open(comparison, part) if index.in_list?
      found = Answer::Proved if holds?(Rule::RepeatsTheComparison) && part.any? { |wanted| repeats?(comparison, wanted) }
      if index.not_empty? && holds?(Rule::CannotHoldForEmpty) && !comparison.operator.is? && !comparison.operator.is_not?
        found = Answer::Proved
      end
      return found unless inside_or
      if holds?(Rule::MayJoinInAnOr) && !index.not_empty? && part.any? { |wanted| wanted.operand == comparison.operand }
        found = {found, Answer::Open}.max
      end
      {found, Answer::Open}.min
    end

    private def repeats?(comparison : Comparison, wanted : Comparison) : Bool
      comparison.operator == wanted.operator && comparison.operand == wanted.operand
    end

    private def stays_open(comparison : Comparison, part : Array(Comparison)) : Answer
      holds?(Rule::StaysOpen) && reads?(comparison, part) ? Answer::Open : Answer::Refused
    end

    private def reads?(comparison : Comparison, part : Array(Comparison)) : Bool
      return true unless holds?(Rule::NamesTheColumn)
      comparison.column == (part.first?.try(&.column) || Column::Key)
    end
  end

  # ---------------------------------------------------------------- moves

  START = Statement.new(:not_empty, :select_where, :alone, KEY_IS_FIVE, KEY_IS_FIVE)

  # Each move changes one fact to its next value.
  MOVES = {
    "name another index"             => ->(item : Statement) { item.copy_with(index: following(item.index)) },
    "move the condition to a clause" => ->(item : Statement) { item.copy_with(place: following(item.place)) },
    "change the form"                => ->(item : Statement) { item.copy_with(form: following(item.form)) },
    "change the first column"        => ->(item : Statement) { item.copy_with(first: item.first.copy_with(column: following(item.first.column))) },
    "change the first operator"      => ->(item : Statement) { item.copy_with(first: item.first.copy_with(operator: following(item.first.operator))) },
    "change the first value"         => ->(item : Statement) { item.copy_with(first: item.first.copy_with(operand: following(item.first.operand))) },
    "change the second column"       => ->(item : Statement) { item.copy_with(second: item.second.copy_with(column: following(item.second.column))) },
    "change the second operator"     => ->(item : Statement) { item.copy_with(second: item.second.copy_with(operator: following(item.second.operator))) },
    "change the second value"        => ->(item : Statement) { item.copy_with(second: item.second.copy_with(operand: following(item.second.operand))) },
  }

  protected def self.following(fact : T) : T forall T
    list = T.values
    list[(fact.value + 1) % list.size]
  end

  # Every statement the moves reach from `START`.
  def self.reached : Array(Statement)
    list = [START]
    seen = Set{START}
    list.each do |item|
      MOVES.each_value do |move|
        found = move.call(item).settled
        list << found if seen.add?(found)
      end
    end
    list
  end

  # ---------------------------------------------------------------- walk

  SCHEMA = ["CREATE TABLE t(k, b)", "CREATE TABLE u(k)"] +
           IndexTerm.values.map { |term| "CREATE INDEX #{term.to_s.underscore} ON t(k) WHERE #{term.sql}" }
  REFUSED = "no query solution"

  # The first statements whose *runs* breaks the rules. Grant runs what is
  # open; C may do either with it.
  def self.first_faults(list_of_runs : Array({Statement, Bool}), open_runs : Bool, broken : Rule? = nil, limit : Int32 = 5) : Array(String)
    expectation = Expectation.new(broken)
    found = [] of String
    list_of_runs.each do |statement, runs|
      answer = expectation.answer(statement)
      next if answer.open? && (runs || !open_runs)
      next if !answer.open? && runs == answer.proved?
      found << "#{answer} by the rules, but it #{runs ? "runs" : "is refused"}: #{statement}, #{statement.index.sql}"
      break if found.size == limit
    end
    found
  end

  # Grant's own decision: preparing the statement plans it and runs nothing.
  def self.runs_of_grant(list_of_statements : Array(Statement)) : Array({Statement, Bool})
    pager = Grant::SQLiteEngine::Pager.open_read_write(Grant::SQLiteEngine::MemoryFileSystem.new, ":memory:")
    session = Grant::SQLiteEngine::Query::Session.new(Grant::SQLiteEngine::Database.new(pager))
    begin
      SCHEMA.each { |sql| session.prepare(sql).step }
      list_of_statements.map do |statement|
        runs = begin
          session.prepare(statement.to_s)
          true
        rescue error : Grant::SQLiteEngine::SQLError
          raise error unless error.message == REFUSED
          false
        end
        {statement, runs}
      end
    ensure
      session.database.close
    end
  end

  def self.runs_of_c(list_of_statements : Array(Statement)) : Array({Statement, Bool})
    database = SQLiteSQLOracle.open_memory
    begin
      SCHEMA.each { |sql| raise sql unless SQLiteSQLOracle::LibOracle.exec(database, sql, nil, nil, nil) == 0 }
      list_of_statements.map do |statement|
        sql = statement.to_s
        status = SQLiteSQLOracle::LibOracle.prepare_v2(database, sql, sql.bytesize, out prepared, nil)
        SQLiteSQLOracle::LibOracle.finalize(prepared)
        message = String.new(SQLiteSQLOracle::LibOracle.errmsg(database))
        raise "#{sql}: #{message}" unless status == 0 || message == REFUSED
        {statement, status == 0}
      end
    ensure
      SQLiteSQLOracle::LibOracle.close_v2(database)
    end
  end
end
