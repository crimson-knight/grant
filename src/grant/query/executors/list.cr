require "../../strict_annotations"
require "../order_key"

module Grant::Query::Executor
  @[TypeBound(Model, Grant::Base)]
  class List(Model)
    include Shared

    def initialize(@sql : String, @args = [] of Grant::Columns::Type)
    end

    def run : Array(Model)
      log @sql, @args

      start_time = Time.instant
      results = [] of Model

      begin
        adapter = Model.adapter
        copy = ->(rows : Array(Model)) { rows.map(&.clone.as(Model)) }
        results = Grant::QueryCache.fetch(adapter, @sql, @args, Model.name, copy) do
          rows = [] of Model
          adapter.run_query(@sql, @args, Model.name, ->(record_set : DB::ResultSet) : Nil {
            plan = Model.__column_plan(record_set, adapter)
            record_set.each do
              rows << Model.from_rs(record_set, plan)
            end
          })
          rows
        end

        duration = Time.instant - start_time
        log_query_with_timing(@sql, @args, duration, results.size, Model.name)
      rescue e
        duration = Time.instant - start_time
        Grant::Logs::SQL.error { "Query failed (#{duration.total_milliseconds}ms) - #{@sql} [#{Model.name}] - #{e.message}" }
        raise e
      end

      results
    end

    private alias OrderKeys = Array(Array(Grant::Columns::Type))

    # :nodoc:
    # Reads the trailing ORDER BY values into *keys* separately from the
    # requested model projection. The query cache stores both together.
    # collar: none, a merged read over shards or IN chunks calls it; executor_spec.cr covers the log, sharded_page_parity_spec.cr and chunked_read_spec.cr the rows and keys.
    def run_with_order_keys(width : UInt32, keys : Array(Array(Grant::Columns::Type))) : Array(Model)
      log @sql, @args
      start_time = Time.instant
      adapter = Model.adapter
      copy = Proc(Tuple(Array(Model), OrderKeys), Tuple(Array(Model), OrderKeys)).new do |batch|
        {batch[0].map(&.clone), batch[1].dup}
      end
      records, order_values = Grant::QueryCache.fetch(adapter, @sql, @args, Model.name, copy) do
        rows = [] of Model
        values = [] of Array(Grant::Columns::Type)
        reader = Proc(DB::ResultSet, Nil).new do |result|
          plan = Model.__column_plan(result, adapter)
          plan.ordinals.pop(width)
          result.each do
            rows << Model.from_rs(result, plan)
            values << Array(Grant::Columns::Type).new(width) { Grant::Query::OrderKey.read(result) }
          end
        end
        adapter.run_query(@sql, @args, Model.name, reader)
        {rows, values}
      end
      keys.concat(order_values)
      log_query_with_timing(@sql, @args, Time.instant - start_time, records.size, Model.name)
      records
    rescue e
      Grant::Logs::SQL.error { "Query failed - #{@sql} [#{Model.name}] - #{e.message}" }
      raise e
    end

    delegate :[], :first?, :first, :each, :group_by, to: :run
    delegate :to_s, to: :run
  end
end
