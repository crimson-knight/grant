require "./builder"
require "./sql_expression"
require "./type_name_rooting"

class Grant::Query::Builder(Model)
  # Plucks columns or SQL expressions as typed tuples. Each keyword names a
  # column (or a trusted expression, written as a quoted key) and gives the
  # Crystal type to read it as; the values are read straight off the result set
  # with `rs.read(Type)`, never boxed into `Grant::Columns::Type`. Nullable
  # columns take a nilable type.
  #
  # Respects WHERE, joins, ORDER, LIMIT and IN-list chunking, and a `none`
  # relation returns `[]`. The type must match what the database returns for
  # the expression (`COUNT(*)` is `Int64`).
  #
  # ```
  # User.where(active: true).pluck_as(id: Int64, name: String)
  # # => [{1_i64, "Ada"}, {2_i64, "Grace"}]
  #
  # Order.group(:status).pluck_as(status: String, "COUNT(*)": Int64)
  # Post.joins(:author).pluck_as("authors.name": String)
  # ```
  def pluck_as(**columns : **T) forall T
    rows = typeof(pluck_as_single([] of String, **columns) { }).new
    return rows if is_none?

    if should_chunk_in?
      if database_chunk_read? || columns.keys.any? { |field| !Grant::Query::SqlExpression.identifier?(field.to_s) }
        return database_chunk_query.pluck_as_single([] of String, **columns) { }
      end
      page = chunk_page
      each_read_chunk(page) do |chunk_query|
        batch = chunk_query.pluck_as_single(page.list_of_columns, **columns) do |keys|
          page.list_of_keys << keys
        end
        rows.concat(batch)
        rows.size.to_u32
      end
      return page.finish(rows)
    end

    with_index_hint_fallback { |query| query.pluck_as_single([] of String, **columns) { } }
  end

  # The first row of `pluck_as`, or `nil` when no row matches.
  #
  # ```
  # User.order(:id).pick_as(id: Int64, name: String) # => {1_i64, "Ada"}
  # ```
  def pick_as(**columns : **T) forall T
    limit(1).pluck_as(**columns).first?
  end

  # Executes one typed pluck (no IN-chunking).
  protected def pluck_as_single(order_columns : Array(String), **columns : **T, & : Array(Grant::Columns::Type) ->) forall T
    # The types are written with `::`, because this code sits inside `Grant`: an
    # app's own `DecimalReading` would name `Grant::Query::DecimalReading` (#771).
    {% begin %}
    {% types = T.keys.map { |key| T[key].instance.stringify.gsub(Grant::Query::TypeNameRooting::NAMED_TUPLE_KEY, Grant::Query::TypeNameRooting::MARKED_NAMED_TUPLE_KEY).gsub(Grant::Query::TypeNameRooting::UNROOTED_NAME, Grant::Query::TypeNameRooting::ROOTED_NAME).gsub(Grant::Query::TypeNameRooting::KEY_MARK_PATTERN, "").id } %}
    names = [{% for key in T.keys %}{{ key.stringify }}, {% end %}] of String
    names.each do |name|
      Grant::Query::SqlExpression.validate!(name, "pluck expression") unless Grant::Query::SqlExpression.identifier?(name)
    end

    names.concat(order_columns)
    typed_assembler = assembler
    sql = typed_assembler.pluck_sql(names)
    arguments = typed_assembler.numbered_parameters
    rows = [] of Tuple({{ types.splat }})

    adapter = Model.adapter
    Grant::Logs::SQL.debug { "Typed pluck - #{sql} [#{Model.name}] [args: #{arguments.size}]" }
    adapter.open(sql, arguments, Model.name) do |db|
      db.query(sql, args: adapter.normalize_bind_values(arguments)) do |rs|
        rs.each do
          rows << { {% for type in types %}rs.read({{ type }}), {% end %} }
          unless order_columns.empty?
            yield Array(Grant::Columns::Type).new(order_columns.size) { rs.read(Grant::Columns::Type) }
          end
        end
      end
    end
    rows
    {% end %}
  end
end
