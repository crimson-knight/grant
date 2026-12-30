require "spec"
require "db"
require "../../../src/grant/drivers/pg/pg"
require "../../../src/grant/drivers/sqlite3/sqlite3"
# As in spec/spec_helper.cr, before Grant: a spec group may start with this file.
require "../../../src/grant/big_decimal"
require "../../../src/grant"
require "../../../src/adapter/**"
require "../../../src/grant/locking"
require "../../../src/adapter/base"
require "../../../src/grant/query/builder"
require "../../../src/grant/query/executors/**"
require "../../../src/grant/query/assemblers/base"
require "../../../src/grant/query/assemblers/sqlite"
require "../../../src/grant/query/assemblers/pg"
require "../../../src/grant/query/assemblers/mysql"
require "../../../src/grant/scale/index_hints"

class Model
  def self.table_name
    "table"
  end

  def self.fields
    ["id", "name", "age", "date_completed", "status", "published"]
  end

  def self.primary_name
    "id"
  end

  # Stub for assembler compile compatibility (lock mode needs adapter type)
  def self.adapter : Grant::Adapter::Base
    raise NotImplementedError.new("Model.adapter not available in query builder specs")
  end

  def self.quote(name : String) : String
    %("#{name}")
  end

  def self.custom_select_statement : String?
    nil
  end

  def self.implicit_order_columns : Array(String)
    [] of String
  end

  # The stub has no Grant::Decimal128 or Grant::Money column, so every
  # condition value binds as given.
  def self.coerce_exact_decimal_value(field : String, value)
    value
  end

  def self.__decimal_lookup?(field : String) : Bool
    false
  end

  # The stub has no decimal key either, so every key binds as given.
  def self.__stored_key(field : String, value : Grant::Columns::Type) : Grant::Columns::Type
    value
  end
end

# The stub-model assembler and builder specs pin the exact SQL of the legacy
# unordered-SELECT shape, which ends in ORDER BY id DESC. Each of those files
# wraps its examples with this helper (`around_each`) so the setting is on only
# while they run: a global hook would leak into every other spec file when the
# whole suite runs in one process. spec/grant/query/implicit_order_spec.cr
# covers the default (no ORDER BY).
def with_legacy_implicit_order(example : Spec::Example::Procsy) : Nil
  previous = Grant.settings.implicit_order
  Grant.settings.implicit_order = true
  begin
    example.run
  ensure
    Grant.settings.implicit_order = previous
  end
end

def query_fields
  Model.fields.join ", "
end

def builder
  {% if (env("CURRENT_ADAPTER") || "sqlite").id == "pg" %}
    Grant::Query::Builder(Model).new Grant::Query::Builder::DbType::Pg
  {% elsif (env("CURRENT_ADAPTER") || "sqlite").id == "mysql" %}
    Grant::Query::Builder(Model).new Grant::Query::Builder::DbType::Mysql
  {% else %}
    Grant::Query::Builder(Model).new Grant::Query::Builder::DbType::Sqlite
  {% end %}
end

def pg_builder
  Grant::Query::Builder(Model).new Grant::Query::Builder::DbType::Pg
end

def sqlite_builder
  Grant::Query::Builder(Model).new Grant::Query::Builder::DbType::Sqlite
end

def ignore_whitespace(expected : String)
  whitespace = "\\s+?"
  compiled = expected.split(/\s/).map { |s| Regex.escape s }.join(whitespace)
  Regex.new "^\\s*#{compiled}\\s*$", Regex::Options::IGNORE_CASE ^ Regex::Options::MULTILINE
end
