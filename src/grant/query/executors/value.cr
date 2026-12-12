require "../../strict_annotations"

module Grant::Query::Executor
  # Runs scalar value queries once per *Scalar* type across all models, rather
  # than duplicating query-cache, connection-pool, and timing code per `Model`.
  # Kept separate from `Value(Model, Scalar)` so callers passing `Grant::Base`
  # itself as `Model` (via `Grant::Base.class` metaclass dispatch) remain valid.
  #
  # :nodoc:
  module ValueRunner(Scalar)
    extend Shared

    def self.run(
      adapter : Grant::Adapter::Base,
      model_name : String,
      sql : String,
      args : Array(Grant::Columns::Type),
      default : Scalar,
    ) : Scalar
      log sql, args
      # db.scalar raises when a query returns 0 results, so I'm using query_one?
      # https://github.com/crystal-lang/crystal-db/blob/7d30e9f50e478cb6404d16d2ce91e639b6f9c476/src/db/statement.cr#L18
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

  class Value(Model, Scalar)
    include Shared

    def initialize(@sql : String, @args = [] of Grant::Columns::Type, @default : Scalar = nil)
    end

    def run : Scalar
      ValueRunner(Scalar).run(Model.adapter, Model.name, @sql, @args, @default)
    end

    delegate :<, :>, :<=, :>=, to: :run
    delegate :to_i, :to_s, to: :run
  end
end
