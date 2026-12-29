require "../../../src/grant/sqlite_engine"

# Every arrangement of signs and parentheses around every literal of
# `default_constant_cases.txt`, in a column of each type, held to what C SQLite
# 3.55.0 stores. The walk runs in memory: once on the function that reads a
# DEFAULT, and once on the whole CREATE TABLE of the stored schema.
module DefaultConstantWalk
  alias Value = Grant::SQLiteEngine::Value
  alias Rules = Grant::SQLiteEngine::Query::DefaultConstant::Rules

  enum Place
    Term
    Name
    Call
    Operator
  end

  # One literal with *minuses* minus signs, in a column of *type*. *older* is
  # what a row older than the column reads and *newer* what a newer one stores;
  # an answer that starts with `!` is an error.
  record Case, literal : String, place : Place, type : String, minuses : UInt8, older : String, newer : String do
    # Whether ALTER TABLE takes the DEFAULT for a table with rows.
    def constant? : Bool
      !@older.starts_with?('!')
    end

    # The DEFAULT written in each way that has this many minus signs.
    def list_of_defaults : Array(String)
      return [@literal] if text_name?
      SHAPES[@minuses].compact_map do |shape|
        next if !shape.starts_with?('(') && !takes_bare?(shape)
        shape.sub("%", @place.operator? && !shape.includes?("(%)") ? "(#{@literal})" : @literal)
      end
    end

    # A name that is not TRUE or FALSE is text, only right after DEFAULT.
    def text_name? : Bool
      @place.name? && !@literal.in?("TRUE", "FALSE")
    end

    private def takes_bare?(shape : String) : Bool
      @place.term? || (@place.name? && shape == "%")
    end
  end

  # Signs and parentheses around a literal, by their number of minus signs.
  SHAPES = [
    ["(%)", "%", "+%", "((%))", "(+%)", "(+(+%))", "(+(+(%)))"],
    ["(-(%))", "-%", "(-%)", "(-+%)", "(+-%)", "((-(+(%))))"],
    ["(-(-(%)))", "(- -%)", "(-(-%))", "(-+-%)", "(+-(+-%))"],
    ["(-(-(-(%))))", "(- - -%)", "(-+(-+(-%)))"],
  ]

  CASES = read_cases({{ read_file("#{__DIR__}/default_constant_cases.txt") }})

  private def self.read_cases(text : String) : Array(Case)
    place = Place::Term
    text.each_line.reject(&.starts_with?('#')).flat_map do |line|
      if line.starts_with?('[')
        place = Place.parse(line[1...-1].rchop('s'))
        next [] of Case
      end
      literal, type, *answers = line.split(" | ")
      # One error stands for every number of minus signs.
      answers = Array.new(SHAPES.size, answers.first) if answers.first.starts_with?('!')
      answers.map_with_index do |answer, minuses|
        older, _, newer = answer.partition(" ~ ")
        Case.new(literal, place, type, minuses.to_u8, older, newer.empty? ? older : newer)
      end
    end.to_a
  end

  # The value that quote() wrote as *text*.
  def self.value(text : String) : Value
    case text
    when "NULL"               then nil
    when .starts_with?("X'")  then text[2...-1].hexbytes
    when .starts_with?('\'')  then text[1...-1].gsub("''", "'")
    when .ends_with?("e+999") then text.starts_with?('-') ? -Float64::INFINITY : Float64::INFINITY
    else                           text.to_i64? || text.to_f64
    end
  end

  # The cases that the function reads otherwise than C, *without* one rule.
  def self.list_of_faults(without : Rules = Rules::None) : Array(String)
    faults_of(without) do |default, affinity|
      expression = Grant::SQLiteEngine::SQL::Parser.parse_default(default).expression
      Grant::SQLiteEngine::Query::DefaultConstant.of(expression, affinity, Rules::All & ~without).try { |constant| {constant.value} }
    end
  end

  # The cases that the stored schema gives an older row otherwise than C.
  def self.list_of_schema_faults : Array(String)
    faults_of(Rules::None) do |default, affinity|
      type = affinity.blob? ? "" : affinity.to_s
      definition = Grant::SQLiteEngine::TableDefinition.parse("CREATE TABLE t(a, c #{type} NOT NULL DEFAULT /* so */ #{default} CHECK (c <> 1), d)")
      column = definition.list_of_columns[1]
      {column.default_value} if column.default_expression.nil?
    end
  end

  # How many defaults one walk reads.
  def self.default_count : UInt32
    CASES.sum(0_u32, &.list_of_defaults.size.to_u32)
  end

  private def self.faults_of(without : Rules, & : String, Grant::SQLiteEngine::Affinity -> Tuple(Value)?) : Array(String)
    faults = [] of String
    CASES.each do |a_case|
      affinity = Grant::SQLiteEngine::Affinity.from_declared_type(a_case.type)
      a_case.list_of_defaults.each do |default|
        read = yield default, affinity
        next if read ? a_case.constant? && same?(read[0], value(a_case.older)) : !a_case.constant?
        prefix = without.none? ? "" : "Without \"#{without.sentence}\" "
        faults << "#{prefix}DEFAULT #{default} of a #{a_case.type} column reads #{read ? read[0].inspect : "nothing"}, and C says #{a_case.older}"
      end
    end
    faults
  end

  private def self.same?(value : Value, other : Value) : Bool
    # -0.0 equals 0.0, and differs from it in the file.
    return value.unsafe_as(UInt64) == other.unsafe_as(UInt64) if value.is_a?(Float64) && other.is_a?(Float64)
    value.class == other.class && value == other
  end
end
