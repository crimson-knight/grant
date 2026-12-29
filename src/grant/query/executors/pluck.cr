require "../../strict_annotations"
require "../decimal_reading"
require "../order_key"

module Grant::Query::Executor
  @[TypeBound(Model, Grant::Base)]
  class Pluck(Model)
    include Shared

    def initialize(@sql : String, @args = [] of Grant::Columns::Type, @fields : Array(String) = [] of String)
    end

    @[TypeOnce]
    def run : Array(Array(Grant::Columns::Type))
      log @sql, @args

      start_time = Time.instant
      results = [] of Array(Grant::Columns::Type)
      declarations = Grant::Query::DecimalReading.declarations(Model, @fields)

      begin
        adapter = Model.adapter
        copy = ->(cached : Array(Array(Grant::Columns::Type))) { cached.map(&.dup) }
        results = Grant::QueryCache.fetch(adapter, @sql, @args, Model.name, copy) do
          rows = [] of Array(Grant::Columns::Type)
          adapter.open(@sql, @args, Model.name) do |db|
            db.query @sql, args: adapter.normalize_bind_values(@args) do |rs|
              rs.each do
                rows << declarations.map { |declaration| Grant::Query::DecimalReading.read(rs, declaration) }
              end
            end
          end
          rows
        end

        duration = Time.instant - start_time
        log_query_with_timing(@sql, @args, duration, results.size, Model.name)
      rescue e
        duration = Time.instant - start_time
        Grant::Logs::SQL.error { "Pluck query failed (#{duration.total_milliseconds}ms) - #{@sql} [#{Model.name}] [fields: #{@fields.join(", ")}] - #{e.message}" }
        raise e
      end

      results
    end

    private alias Rows = Array(Array(Grant::Columns::Type))

    # Reads the last *width* columns of every row into *keys* as the ORDER BY
    # values of a merge, and returns the rows without them.
    # :nodoc:
    @[TypeOnce]
    def run_with_order_keys(width : UInt32, keys : Array(Array(Grant::Columns::Type))) : Array(Array(Grant::Columns::Type))
      log @sql, @args
      start_time = Time.instant
      adapter = Model.adapter
      declarations = Grant::Query::DecimalReading.declarations(Model, @fields.first(@fields.size - width.to_i32))
      copy = Proc(Tuple(Rows, Rows), Tuple(Rows, Rows)).new { |batch| {batch[0].map(&.dup), batch[1].dup} }
      rows, order_values = Grant::QueryCache.fetch(adapter, @sql, @args, Model.name, copy) do
        batch = Rows.new
        values = Rows.new
        reader = Proc(DB::ResultSet, Nil).new do |result|
          result.each do
            batch << declarations.map { |declaration| Grant::Query::DecimalReading.read(result, declaration) }
            values << Array(Grant::Columns::Type).new(width) { Grant::Query::OrderKey.read(result) }
          end
        end
        adapter.run_query(@sql, @args, Model.name, reader)
        {batch, values}
      end
      keys.concat(order_values)
      log_query_with_timing(@sql, @args, Time.instant - start_time, rows.size, Model.name)
      rows
    rescue e
      Grant::Logs::SQL.error { "Pluck query failed - #{@sql} [#{Model.name}] [fields: #{@fields.join(", ")}] - #{e.message}" }
      raise e
    end
  end
end
