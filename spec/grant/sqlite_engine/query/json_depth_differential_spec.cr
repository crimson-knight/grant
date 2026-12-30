require "../../../support/sqlite_engine/json_nesting"
require "../../../support/sqlite_engine/stated_answers"

# The JSON functions next to the nesting limit of 1000, for arrays and for
# objects: every depth from 998 to 1002, with the last one each function
# accepts and the exact error of the next.
private module JsonDepth
  extend self

  DEPTHS = 998_u16..1002_u16

  MALFORMED = "malformed JSON"
  PATH      = "JSON path too deep"
  NESTED    = "JSON nested too deep"

  # Yields each kind of container with each depth.
  def each(answers : StatedAnswers, & : JsonNesting, UInt16 ->) : Nil
    JsonNesting.each do |nesting|
      DEPTHS.each do |depth|
        answers.about("#{nesting}, #{depth}:")
        yield nesting, depth
      end
    end
  end

  # One row of one value up to the depth *last*, and *error* past it.
  def up_to(last : UInt16, depth : UInt16, value : Grant::SQLiteEngine::Value, error : String) : StatedAnswers::Rows | String
    depth <= last ? [[value] of Grant::SQLiteEngine::Value] : error
  end

  # What json_pretty() writes for *depth* containers when its indent is ''.
  def pretty(nesting : JsonNesting, depth : UInt16, inner : String) : String
    String.build do |io|
      depth.times { io << (nesting.arrays? ? "[\n" : %({\n"a": )) }
      io << inner
      depth.times { io << (nesting.arrays? ? "\n]" : "\n}") }
    end
  end
end

describe "JSON next to the nesting limit of 1000" do
  StatedAnswers.check "reads text nested 1000 deep, and calls deeper text malformed" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      text = nesting.text(depth)
      fits = depth <= 1000 ? 1_i64 : 0_i64
      answers.expect("SELECT json('#{text}')", JsonDepth.up_to(1000, depth, text, JsonDepth::MALFORMED))
      answers.expect("SELECT json(jsonb('#{text}'))", JsonDepth.up_to(1000, depth, text, JsonDepth::MALFORMED))
      answers.expect("SELECT json_valid('#{text}')", [[fits]])
      answers.expect("SELECT json_error_position('#{text}') = 0", [[fits]])
      answers.expect("SELECT json_array(json('#{text}'))", JsonDepth.up_to(1000, depth, "[#{text}]", JsonDepth::MALFORMED))
      answers.expect("SELECT json(jsonb_array(json('#{text}')))", JsonDepth.up_to(999, depth, "[#{text}]", JsonDepth::MALFORMED))
      answers.expect("SELECT json_patch('#{text}', '#{nesting.text(depth, "2")}')", JsonDepth.up_to(1000, depth, nesting.text(depth, "2"), JsonDepth::MALFORMED))
    end
  end

  StatedAnswers.check "follows a path of 999 steps, and refuses one of 1000" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      document = "'#{nesting.text(1000)}'"
      path = nesting.path(depth)
      below = depth <= 1000 ? 1000_u16 - depth : 0_u16
      found = nesting.text(below)
      answers.expect("SELECT json_extract(#{document}, '#{path}')", JsonDepth.up_to(999, depth, found, JsonDepth::PATH))
      answers.expect("SELECT #{document} -> '#{path}'", JsonDepth.up_to(999, depth, found, JsonDepth::PATH))
      answers.expect("SELECT json_type(#{document}, '#{path}')", JsonDepth.up_to(999, depth, nesting.json_type, JsonDepth::PATH))
      answers.expect("SELECT json_array_length(#{document}, '#{path}')", JsonDepth.up_to(999, depth, nesting.arrays? ? 1_i64 : 0_i64, JsonDepth::PATH))
      bad_path = "bad JSON path: '#{path}'"
      answers.expect("SELECT value FROM json_each(#{document}, '#{path}')", JsonDepth.up_to(999, depth, depth == 999 ? 1_i64 : nesting.text(1), bad_path))
      answers.expect("SELECT count(*) FROM json_tree(#{document}, '#{path}')", JsonDepth.up_to(999, depth, below.to_i64 + 1, bad_path))
    end
  end

  StatedAnswers.check "edits what stands 999 steps down, and refuses 1000" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      document = nesting.text(1000)
      path = nesting.path(depth)
      answers.expect("SELECT json_set('#{document}', '#{path}', 2)", JsonDepth.up_to(999, depth, nesting.text(depth, "2"), JsonDepth::PATH))
      answers.expect("SELECT json_replace('#{document}', '#{path}', 2)", JsonDepth.up_to(999, depth, nesting.text(depth, "2"), JsonDepth::PATH))
      answers.expect("SELECT json_insert('#{document}', '#{path}', 2)", JsonDepth.up_to(999, depth, document, JsonDepth::PATH))
      answers.expect("SELECT json_remove('#{document}', '#{path}')", JsonDepth.up_to(999, depth, nesting.text(depth - 1_u16, nesting.empty), JsonDepth::PATH))
    end
  end

  StatedAnswers.check "builds a path of 1000 steps, and refuses one of 1001" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      path = nesting.path(depth)
      built = nesting.text(depth, "2")
      answers.expect("SELECT json_insert('#{nesting.empty}', '#{path}', 2)", JsonDepth.up_to(1000, depth, built, JsonDepth::PATH))
      answers.expect("SELECT json_set('#{nesting.text(500, nesting.empty)}', '#{path}', 2)", JsonDepth.up_to(1000, depth, built, JsonDepth::PATH))
    end
  end

  StatedAnswers.check "writes an edited value of 1000 levels, or 1001 when the edit built containers" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      text = nesting.text(depth)
      half = nesting.text(300, nesting.empty)
      answers.expect("SELECT json_set('#{nesting.text(500)}', '#{nesting.path(500)}', json('#{nesting.text(depth - 500_u16)}'))", JsonDepth.up_to(1000, depth, text, JsonDepth::NESTED))
      answers.expect("SELECT json_set('#{half}', '#{nesting.path(301)}', json('#{nesting.text(depth - 301_u16)}'))", JsonDepth.up_to(1000, depth, text, JsonDepth::NESTED))
      answers.expect("SELECT json_set('#{half}', '#{nesting.path(500)}', json('#{nesting.text(depth - 500_u16)}'))", JsonDepth.up_to(1001, depth, text, JsonDepth::NESTED))
    end
  end

  StatedAnswers.check "writes JSONB of 1000 levels as text, and refuses 1001" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      binary = nesting.jsonb_sql(depth)
      text = nesting.text(depth)
      inner = nesting.text(depth - 1_u16)
      answers.expect("SELECT json(#{binary})", JsonDepth.up_to(1000, depth, text, JsonDepth::NESTED))
      answers.expect("SELECT json_extract(#{binary}, '$')", JsonDepth.up_to(1000, depth, text, JsonDepth::NESTED))
      answers.expect("SELECT json_array(#{binary})", JsonDepth.up_to(1000, depth, "[#{text}]", JsonDepth::NESTED))
      answers.expect("SELECT json_group_array(#{binary})", JsonDepth.up_to(1000, depth, "[#{text}]", JsonDepth::NESTED))
      # One level goes away before the rest is written.
      answers.expect("SELECT json_extract(#{binary}, '#{nesting.path(1)}')", JsonDepth.up_to(1001, depth, inner, JsonDepth::NESTED))
      answers.expect("SELECT value FROM json_each(#{binary})", JsonDepth.up_to(1001, depth, inner, JsonDepth::NESTED))
      # Nothing is written here.
      # Grant's json_tree() writes the value of every row, C's only when the
      # statement reads it, so the two part at 1001.
      answers.expect("SELECT count(*) FROM json_tree(#{binary})", [[depth.to_i64 + 1]]) if depth <= 1000
      answers.expect("SELECT json_valid(#{binary}, 4)", [[1_i64]])
      answers.expect("SELECT json_valid(#{binary}, 8)", [[depth <= 999 ? 1_i64 : 0_i64]])
    end
  end

  StatedAnswers.check "indents 999 levels, or 1000 when the innermost is empty" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      answers.expect("SELECT json_pretty(#{nesting.jsonb_sql(depth)}, '')", JsonDepth.up_to(999, depth, JsonDepth.pretty(nesting, depth, "1"), JsonDepth::NESTED))
      above = depth - 1_u16
      answers.expect("SELECT json_pretty(#{nesting.jsonb_sql(above, nesting.empty)}, '')", JsonDepth.up_to(1000, depth, JsonDepth.pretty(nesting, above, nesting.empty), JsonDepth::NESTED))
    end
  end

  StatedAnswers.check "merges JSONB objects of 1000 levels, and replaces an array of any depth" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      last = nesting.objects? ? 1000_u16 : JsonDepth::DEPTHS.end
      answers.expect("SELECT json_type(jsonb_patch(#{nesting.jsonb_sql(depth)}, #{nesting.jsonb_sql(depth, "2")}))", JsonDepth.up_to(last, depth, nesting.json_type, JsonDepth::NESTED))
    end
  end

  StatedAnswers.check "adds JSONB objects of 1001 levels under a new name, and an array of any depth" do |answers|
    JsonDepth.each(answers) do |nesting, depth|
      last = nesting.objects? ? 1001_u16 : JsonDepth::DEPTHS.end
      answers.expect("SELECT json_type(jsonb_patch('{}', #{nesting.jsonb_sql(depth, "2")}))", JsonDepth.up_to(last, depth, nesting.json_type, JsonDepth::NESTED))
    end
  end
end
