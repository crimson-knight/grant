require "../../strict_annotations"

module Grant::Query::Executor
  # :nodoc:
  # Runs scalar value queries once per *Scalar* type across all models, rather
  # than duplicating query-cache, connection-pool, and timing code per `Model`.
  # Kept separate from `Value(Model, Scalar)` so callers passing `Grant::Base`
  # itself as `Model` (via `Grant::Base.class` metaclass dispatch) remain valid.
  module ValueRunner(Scalar)
    extend Shared

    # :nodoc:
    # Returns the first scalar or *default* when the query returns no row.
    def self.run(
      adapter : Grant::Adapter::Base,
      model_name : String,
      sql : String,
      args : Array(Grant::Columns::Type),
      default : Scalar,
    ) : Scalar
      log sql, args
      if default.nil?
        raise "No default provided"
      end

      start_time = Time.instant
      begin
        result = Grant::QueryCache.fetch(adapter, sql, args, model_name) do
          adapter.open(sql, args, model_name) do |db|
            db.query_one?(sql, args: adapter.normalize_bind_values(args), as: Scalar) || default
          end
        end

        duration = Time.instant - start_time
        log_query_with_timing(sql, args, duration, 1, model_name)
        result
      rescue err : ::Exception
        duration = Time.instant - start_time
        Grant::Logs::SQL.error { "Query failed (#{duration.total_milliseconds}ms) - #{sql} [#{model_name}] - #{err.message}" }
        raise err
      end
    end
  end

  # Executes a scalar query using the connection and cache for *Model*.
  class Value(Model, Scalar)
    include Shared

    # Stores *sql*, its bind arguments and the fallback for an empty result.
    def initialize(@sql : String, @args = [] of Grant::Columns::Type, @default : Scalar = nil)
    end

    # Returns the typed scalar or the supplied default when no row matches.
    def run : Scalar
      ValueRunner(Scalar).run(Model.adapter, Model.name, @sql, @args, @default)
    end

    delegate :<, :>, :<=, :>=, to: :run
    delegate :to_i, :to_s, to: :run
  end
end
