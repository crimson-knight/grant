require "../strict_annotations"

# `includes` that filters on an included association's table, and `eager_load`,
# load the association through a JOIN in ActiveRecord: the rows that match the
# WHERE are the rows the association holds. Grant loads associations in a second
# query, so it joins for the filter and then repeats the conditions that name
# only the association's table on that second query.
class Grant::Query::Builder(Model)
  # Joins the tables of included associations that the WHERE conditions refer
  # to (so `includes` behaves as `eager_load` there), and returns, for each
  # association loaded through a join, the conditions that mention only its table.
  # collar: none, Builder#select calls select_single via the index hint block. Its filtered includes cases are in w6_unscope_all_components_spec.cr.
  protected def association_restrictions : Hash(Symbol, Array(WhereField))
    restrictions = {} of Symbol => Array(WhereField)
    return restrictions if @includes_associations.empty? && @eager_load_associations.empty?

    referenced = referenced_where_tables
    # Conditions render flat (`a OR b AND c`), so a condition taken out of an
    # OR chain would change meaning on the association query and drop rows the
    # join matched. With an OR present the association loads all its rows.
    replayable = @where_fields.each_with_index.none? { |field, index| index > 0 && field[:join] == :or }
    included = requested_association_names(@includes_associations)
    eager = requested_association_names(@eager_load_associations)
    (included | eager).each do |name|
      reflection = Grant::AssociationRegistry.reflection(Model.name, name.to_s)
      next unless reflection
      next if reflection.polymorphic? || reflection.through?
      target_table = reflection.klass.table_name
      filtered = included.includes?(name) && referenced.includes?(target_table)
      next unless filtered || eager.includes?(name)

      ensure_association_join(name, target_table, filtered)
      restrictions[name] = replayable ? where_fields_for_table(target_table) : [] of WhereField
    end
    restrictions
  end

  # A filtered include still needs its join after eager loading leaves.
  # collar: none, Builder#select reaches this through the index hint block. See the filtered includes cases in w6_unscope_all_components_spec.cr.
  private def ensure_association_join(association : Symbol, target_table : String, filtered : Bool) : Nil
    if clause = @join_clauses.find { |candidate| candidate[:table] == target_table }
      # The qualifier binds this exact clause. Resolving another association
      # for the same table can produce an alias with a different ON predicate.
      if filtered && notes.eager_load_joins.includes?(clause)
        clause_with_prerequisites(clause).each { |needed| add_join_clause(needed) }
        distinct!
      end
    else
      add_eager_load_join(association, self, eager: !filtered)
    end
  end

  # *clause* and every earlier clause its ON condition depends on, in join
  # order. A through hop such as `w6j_comments ON w6j_comments.post_id =
  # w6j_posts.id` needs the `w6j_posts` clause that precedes it.
  # collar: none, Builder#select reaches this through the index hint block. See the filtered through-path case in w6_joins_scope_alias_spec.cr.
  private def clause_with_prerequisites(clause : Grant::Query::JoinSupport::Clause) : Array(Grant::Query::JoinSupport::Clause)
    position = @join_clauses.index(clause) || return [clause]
    needed_names = Grant::TextMatching.qualifiers_in(clause[:on]).to_set
    list_of_needed_clauses = [clause]
    position.downto(1) do |offset|
      candidate = @join_clauses[offset - 1]
      provided = Grant::Query::JoinSupport.qualifiers(candidate)
      next unless provided.any? { |name| needed_names.includes?(name) }

      list_of_needed_clauses.unshift(candidate)
      Grant::TextMatching.qualifiers_in(candidate[:on]).each { |name| needed_names << name }
    end
    list_of_needed_clauses
  end

  # collar: none, Builder#select reaches these names via select_single in the index hint block. See w6_unscope_all_components_spec.cr.
  private def requested_association_names(list_of_requests : Array(Grant::Includes)) : Set(Symbol)
    names = Set(Symbol).new
    list_of_requests.each do |request|
      if request.is_a?(Symbol)
        names << request
      elsif request.is_a?(Hash)
        request.each_key { |name| names << name }
      end
    end
    names
  end

  @[TypeOnce]
  private def referenced_where_tables : Set(String)
    tables = Set(String).new
    @where_fields.each do |field|
      qualifiers_of(field).each { |qualifier| tables << qualifier }
    end
    tables
  end

  # The WHERE conditions that refer only to *table*, safe to replay on a query
  # over that table alone. A list that this query sends as one array is replayed
  # as the statement it became: the list to split on that query is the one with
  # the parents' keys.
  @[TypeOnce]
  # collar: none, #association_restrictions alone calls it; in_one_array_spec.cr covers it through eager_load
  private def where_fields_for_table(table : String) : Array(WhereField)
    @where_fields.compact_map do |field|
      qualifiers = qualifiers_of(field)
      next if qualifiers.empty? || qualifiers.any? { |qualifier| qualifier != table }
      one_array_statement(field) || field
    end
  end

  @[TypeOnce]
  private def qualifiers_of(field : WhereField) : Array(String)
    qualifiers = [] of String
    if field.is_a?(NamedTuple(join: Symbol, field: String, operator: Symbol, value: Grant::Columns::Type))
      parts = field[:field].split('.')
      qualifiers << parts.first if parts.size == 2
    elsif field.is_a?(NamedTuple(join: Symbol, stmt: String, value: Grant::Columns::Type))
      scan_qualifiers(field[:stmt], qualifiers)
    elsif field.is_a?(NamedTuple(join: Symbol, stmt: String, values: Array(Grant::Columns::Type)))
      scan_qualifiers(field[:stmt], qualifiers)
    end
    qualifiers
  end

  @[TypeOnce]
  private def scan_qualifiers(statement : String, into qualifiers : Array(String)) : Nil
    qualifiers.concat(Grant::TextMatching.qualifiers_in(statement))
  end
end
