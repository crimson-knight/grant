# JSON of a chosen nesting, as arrays or as objects, with the path into it.
enum JsonNesting
  Arrays
  Objects

  # *depth* containers around *inner*.
  def text(depth : UInt16, inner : String = "1") : String
    String.build do |io|
      depth.times { io << (arrays? ? "[" : %({"a":)) }
      io << inner
      depth.times { io << (arrays? ? ']' : '}') }
    end
  end

  # The path *steps* containers down.
  def path(steps : UInt16) : String
    String.build do |io|
      io << '$'
      steps.times { io << (arrays? ? "[0]" : ".a") }
    end
  end

  # One container without elements.
  def empty : String
    arrays? ? "[]" : "{}"
  end

  # What json_type() calls such a container.
  def json_type : String
    arrays? ? "array" : "object"
  end

  # SQL that gives JSONB of *depth* containers around *inner*. Text is parsed
  # only 1000 deep, so the lower part is put into an upper part of 500.
  def jsonb_sql(depth : UInt16, inner : String = "1") : String
    "jsonb_set('#{text(500)}', '#{path(500)}', jsonb('#{text(depth - 500_u16, inner)}'))"
  end
end
