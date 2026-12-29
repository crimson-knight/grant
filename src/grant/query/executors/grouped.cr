require "../../strict_annotations"
require "../decimal_reading"

module Grant::Query::Executor
  @[TypeBound(Model, Grant::Base)]
  class Grouped(Model)
    include Shared

    def initialize(@sql : String, @keys : Array(Grant::Query::DecimalReading::Declaration), @args = [] of Grant::Columns::Type)
    end

    @[TypeOnce]
    def run : Hash(Array(Grant::Columns::Type), Int64)
      log @sql, @args

      adapter = Model.adapter
      Grant::QueryCache.fetch(adapter, @sql, @args, Model.name, ->(cached : Hash(Array(Grant::Columns::Type), Int64)) { cached.dup }) do
        results = {} of Array(Grant::Columns::Type) => Int64
        adapter.open(@sql, @args, Model.name) do |db|
          db.query @sql, args: adapter.normalize_bind_values(@args) do |rows|
            rows.each do
              key = @keys.map { |declaration| Grant::Query::DecimalReading.read(rows, declaration) }
              results[key] = rows.read(Int64)
            end
          end
        end
        results
      end
    end
  end
end
