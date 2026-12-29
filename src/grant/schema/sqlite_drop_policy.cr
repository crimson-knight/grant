module Grant::Schema
  # :nodoc:
  # Decides whether a SQLite drop needs the author's permission.
  struct SqliteDropPolicy
    alias Key = NamedTuple(table: ::String, action: ::String, self_reference: Bool, matches: Bool)

    # Takes the connection setting and the author’s permission for this call.
    def initialize(@enforced : Bool, @allowed : Bool)
    end

    # collar: none, sqlite_drop_policy_spec.cr covers all four settings of these two flags.
    def checks? : Bool
      @enforced && !@allowed
    end

    # Lists each live external table and action once, in display order.
    # collar: none, the result is a list. sqlite_drop_policy_spec.cr checks every list through three keys.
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
