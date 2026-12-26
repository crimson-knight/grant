require "./attribute_filter"

module Grant
  class Settings
    property default_timezone : Time::Location = Time::Location.load(Grant::TIME_ZONE)

    def default_timezone=(name : String)
      @default_timezone = Time::Location.load(name)
    end

    # How Grant behaves when an index hint cannot be honored — either because
    # the adapter has no hint syntax (e.g. PostgreSQL), the hint kind is
    # unsupported (e.g. SQLite `IGNORE`), or the named index does not exist.
    #
    # - `:warn` (default) — log a warning and re-run the query WITHOUT the hint.
    #   Always succeeds; hints change the plan, never the results.
    # - `:strict` — raise `Grant::UnsupportedIndexHintError` (or surface the DB
    #   error) so misconfigured hints fail loudly.
    # - `:ignore` — silently drop the unsupported hint (no warning, no error).
    #
    # See `docs/large_tables.md`.
    property index_hint_mode : Symbol = :warn

    # The maximum number of values Grant will place in a single `IN (...)`
    # clause before transparently splitting the query into multiple chunked
    # queries. Drivers and databases cap the number of bind parameters per
    # statement (e.g. SQLite's `SQLITE_MAX_VARIABLE_NUMBER`); chunking keeps a
    # massive `where(col: huge_array)` from blowing that cap.
    #
    # Per-query override: `.in_chunks(of: n)`. See `docs/large_tables.md`.
    property in_clause_limit : Int32 = 1000

    # `in_clause_limit` for a query that is about to use it, refused below 1
    # (#332).
    #
    # :nodoc:
    # collar: none, where_tuples, the finders by a list of keys, the composite preloads and the chunked reads call it; its boundary specs are those of #where_tuples and #find_keys in composite/find_where_spec.cr and of the preloads in composite/associations_spec.cr.
    def positive_in_clause_limit : Int32
      limit = @in_clause_limit
      raise ArgumentError.new("in_clause_limit must be positive") if limit <= 0
      limit
    end

    # When true, `Grant::StatementInvalid#binds` holds each bind value (cut to
    # 64 characters, at most 20 kept) instead of `[FILTERED]`. Leave it off in
    # production so an exception message or log line cannot leak a secret;
    # turn it on while configuring a development environment.
    property? capture_statement_bind_values : Bool = false

    @health_checks_enabled : Atomic(Bool) = Atomic(Bool).new(true)

    # Returns whether `Grant::HealthMonitor` starts background health-probe
    # fibers for newly registered connections (defaults to `true`). On-demand
    # `#check_health_now`, `#verify!`, `ConnectionRegistry.verify!`, and opt-in
    # `PoolReaper` sweeps still run when `false`.
    def health_checks_enabled? : Bool
      @health_checks_enabled.get
    end

    # Sets whether `Grant::HealthMonitor` starts background health-probe fibers
    # for newly registered connections. Set to `false` during boot when running
    # against a local SQLite file or managing liveness checks outside Grant;
    # individual connections can also opt out via `health_check: false` on
    # `Grant::ConnectionRegistry.establish_connection`. A monitor that is already
    # running keeps running until its connection is registered again or its
    # health check interval is changed. A connection with a `url_provider` is
    # registered with its monitor on first use, so it takes the value of that
    # moment.
    def health_checks_enabled=(enabled : Bool) : Bool
      @health_checks_enabled.set(enabled)
      enabled
    end

    # Role name that `connected_to(role: ...)` treats as the writer. `:primary`,
    # the role of a model that never chose one, is an alias of it.
    getter writing_role : Symbol = :writing

    # Role name that `connected_to(role: ...)` treats as the reader. Switching to
    # it prevents writes, as in ActiveRecord.
    getter reading_role : Symbol = :reading

    def writing_role=(role : Symbol)
      raise ArgumentError.new("writing_role must differ from reading_role (got #{role.inspect})") if role == @reading_role
      @writing_role = role
    end

    def reading_role=(role : Symbol)
      raise ArgumentError.new("reading_role must differ from writing_role (got #{role.inspect})") if role == @writing_role
      @reading_role = role
    end

    # Legacy implicit ordering. When `true`, an unordered SELECT gets
    # `ORDER BY <primary key> DESC` appended (Grant's behavior before the
    # relation-core rework). When `false` (the default), unordered relations
    # carry no `ORDER BY`, like ActiveRecord; `first`, `last`, the ordinal
    # finders and `find_each` still order by `implicit_order_column`s and the
    # primary key. The flag exists for one release so apps that depended on
    # the newest-first default can opt back in.
    property implicit_order : Bool = false

    # Attribute names (String, matched as a case-insensitive substring) and
    # patterns (`Grant::AttributeNamePattern`) whose values `inspect` prints as
    # `[FILTERED]`, for every model. Encrypted columns are always filtered. A
    # model adds its own with `filter_attributes :token`. To filter with a
    # `Regex`, `require "grant/regex"`, which also accepts an
    # `Array(String | Regex)` here.
    property filter_attributes : Array(Grant::AttributeFilter) = [] of Grant::AttributeFilter

    # The most `load_async`/`async_*` queries that run at once, across the
    # process. Each one holds a pool connection while it runs, so keep this at
    # or below the connection pool size; later queries wait for a free slot
    # instead of starving the pool. Like ActiveRecord's async executor, the
    # default is 4.
    getter async_pool_size : Int32 = 4

    def async_pool_size=(size : Int32)
      raise ArgumentError.new("async_pool_size must be at least 1 (got #{size})") if size < 1
      @async_pool_size = size
    end

    # The most statements one query cache (`Grant.cache { }`) keeps; the least
    # recently used entry is dropped first. `0` turns caching off.
    getter query_cache_max_entries : Int32 = 100

    def query_cache_max_entries=(size : Int32)
      raise ArgumentError.new("query_cache_max_entries must not be negative (got #{size})") if size < 0
      @query_cache_max_entries = size
    end

    # The engines `sqlite_engine` accepts.
    SQLITE_ENGINES = {:libsqlite3, :grant}

    # The engine Grant's SQLite driver runs SQL with. Each connection reads it
    # when it opens, so set it in `config/initializers/grant.cr` before the
    # first query.
    #
    # - `:libsqlite3` — the system's C SQLite library. The default in a
    #   program that requires `grant/adapter/sqlite`.
    # - `:grant` — Grant's pure-Crystal engine (`Grant::SQLiteEngine`), which
    #   runs SQL with no C library, reads and writes real SQLite files
    #   (rollback journal and WAL), and raises
    #   `Grant::SQLiteEngine::UnsupportedSQL` naming any construct it leaves
    #   out (triggers, virtual tables, `load_extension`). The default in a
    #   program that requires `grant/adapter/sqlite/grant_engine` instead,
    #   which links no C SQLite library.
    #
    # `:grant` is refused in a program that did not require
    # `grant/adapter/sqlite/grant_engine` (the engine is compiled in only
    # then). `:libsqlite3` is refused in a program without the C engine (one that
    # required only `grant/adapter/sqlite/grant_engine`, or was built with
    # `-Dgrant_without_libsqlite3`).
    def sqlite_engine : Symbol
      @sqlite_engine || (libsqlite3_compiled_in? ? :libsqlite3 : :grant)
    end

    def sqlite_engine=(engine : Symbol)
      unless SQLITE_ENGINES.includes?(engine)
        raise ArgumentError.new("sqlite_engine must be :libsqlite3 or :grant (got #{engine.inspect})")
      end
      if engine == :grant && !grant_engine_compiled_in?
        raise ArgumentError.new("sqlite_engine :grant needs Grant's own SQLite engine: require \"grant/adapter/sqlite/grant_engine\"")
      end
      if engine == :libsqlite3 && !libsqlite3_compiled_in?
        raise ArgumentError.new("sqlite_engine :libsqlite3 needs the C SQLite engine: require \"grant/adapter/sqlite\" " \
                                "(or \"grant/adapter/sqlite/libsqlite3\"), in a program built without -Dgrant_without_libsqlite3")
      end
      @sqlite_engine = engine
    end

    @sqlite_engine : Symbol? = nil

    # Whether the program has Grant's own SQLite engine compiled in: it
    # required `grant/adapter/sqlite/grant_engine` (or was built with
    # -Dgrant_without_libsqlite3). Decided at compile time from what the
    # program required, so a program without it compiles none of the engine.
    private def grant_engine_compiled_in? : Bool
      {% if Grant.has_constant?("SQLite3") %}
        Grant::SQLite3::Engine.grant_engine_compiled_in?
      {% else %}
        false
      {% end %}
    end

    # Whether the program has the C SQLite engine compiled in. Decided at
    # compile time from what the program required, so a program without it
    # never references (or links) libsqlite3.
    private def libsqlite3_compiled_in? : Bool
      {% if Grant.has_constant?("SQLite3") %}
        Grant::SQLite3::Engine.libsqlite3_compiled_in?
      {% else %}
        false
      {% end %}
    end

    # When set, every statement a Grant SQLite connection prepares is written
    # here, one per line, with each newline inside a statement written as a
    # space. Grant's spec suite sets it from `GRANT_SQL_CAPTURE` to record the
    # SQL corpus the pure-Crystal engine is tested against.
    property sqlite_statement_capture : IO? = nil

    def index_hint_mode=(mode : Symbol)
      unless {:warn, :strict, :ignore}.includes?(mode)
        raise ArgumentError.new("index_hint_mode must be :warn, :strict, or :ignore (got #{mode.inspect})")
      end
      @index_hint_mode = mode
    end
  end

  def self.settings
    @@settings ||= Settings.new
  end
end
