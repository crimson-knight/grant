# crystal: strict

require "../../strict_annotations"
require "../decimal_reading"

module Grant::Query::Executor
  alias AggregateRow = Tuple(Array(Grant::Columns::Type), Grant::Columns::Type)

  # Runs an aggregate query that returns the group key columns (none for an
  # ungrouped aggregate) followed by one aggregate value, and returns one
  # `{key, value}` pair per row. A grouped aggregate is one GROUP BY statement,
  # never a query per key. *keys* says what the model declares about each group
  # key column, and *value* what it declares about a minimum or maximum.
  @[TypeBound(Model, Grant::Base)]
  class Aggregate(Model)
    include Shared

    def initialize(@sql : String, @args : Array(Grant::Columns::Type), @keys : Array(Grant::Query::DecimalReading::Declaration), @value : Grant::Query::DecimalReading::Declaration)
    end

    def run : Array(AggregateRow)
      log @sql, @args

      start_time = Time.instant
      rows = [] of AggregateRow

      begin
        adapter = Model.adapter
        copy = ->(cached : Array(AggregateRow)) { cached.map { |row| {row[0].dup, row[1]} } }
        rows = Grant::QueryCache.fetch(adapter, @sql, @args, Model.name, copy) do
          fresh = [] of AggregateRow
          adapter.open(@sql, @args, Model.name) do |db|
            db.query @sql, args: adapter.normalize_bind_values(@args) do |rs|
              rs.each do
                key = @keys.map { |declaration| Grant::Query::DecimalReading.read(rs, declaration) }
                fresh << {key, Grant::Query::DecimalReading.read(rs, @value)}
              end
            end
          end
          fresh
        end

        log_query_with_timing(@sql, @args, Time.instant - start_time, rows.size, Model.name)
      rescue e
        Grant::Logs::SQL.error { "Aggregate query failed (#{(Time.instant - start_time).total_milliseconds}ms) - #{@sql} [#{Model.name}] - #{e.message}" }
        raise e
      end

      rows
    end
  end
end
