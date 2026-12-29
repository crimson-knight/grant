module Grant::Schema
  # :nodoc:
  # Decides whether a SQLite drop needs the author's permission.
  struct SqliteDropPolicy
    alias Key = NamedTuple(table: ::String, action: ::String, self_reference: Bool, matches: Bool)

    # Takes the connection setting and the author’s permission for this call.
    def initialize(@enforced : Bool, @allowed : Bool)
    end

    # Requires a catalog check only for an enforced drop without permission.
    def checks? : Bool
      @enforced && !@allowed
    end

    # Lists each live external table and action once, in display order.
    # An empty result permits the drop.
    def refusals(keys : Array(Key)) : Array(::String)
      actions = [] of ::String
      return actions unless checks?
      keys.each do |key|
        next if key[:self_reference]
        next unless key[:matches]
        table = key[:table].gsub('"', %(""))
        actions << %("#{table}" (ON DELETE #{key[:action]}))
      end
      actions.uniq!
      actions.sort!
    end
  end
end
