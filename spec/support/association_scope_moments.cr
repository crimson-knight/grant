# The five calls that join an association by its scope, asked at three moments:
# in the main file, in a request to a server that the main file starts, and
# after the end of the main file. This file declares the facts, the rules and
# the moves once. association_scope_moments/server.cr and
# spec/grant/query/association_scope_moments_spec.cr both ask with it.
{% begin %}
  {% adapter = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class ScopeMomentPost < Grant::Base
    connection {{ adapter }}
    table scope_moment_posts

    column id : Int64, primary: true
    column owner_id : Int64?
    column state : String
  end

  class ScopeMomentBadge < Grant::Base
    connection {{ adapter }}
    table scope_moment_badges

    column id : Int64, primary: true
    column owner_id : Int64?
    column state : String
  end

  class ScopeMomentLink < Grant::Base
    connection {{ adapter }}
    table scope_moment_links

    column id : Int64, primary: true
    column owner_id : Int64?
    column post_id : Int64?
    column state : String

    belongs_to :post, class_name: ScopeMomentPost, foreign_key: post_id, optional: true
    belongs_to :open_post, -> { where(state: "open") }, class_name: ScopeMomentPost, foreign_key: post_id, optional: true
  end

  class ScopeMomentOwner < Grant::Base
    connection {{ adapter }}
    table scope_moment_owners

    # Only this model has the constant, so a scope that names it is right only inside the model's body.
    WANTED_STATE = "open"

    column id : Int64, primary: true
    column favorite_id : Int64?

    has_many :links, class_name: ScopeMomentLink, foreign_key: owner_id
    has_many :links_by_hand, -> { where(state: "open") }, class_name: ScopeMomentLink, foreign_key: owner_id
    has_many :posts, class_name: ScopeMomentPost, foreign_key: owner_id
    has_many :open_posts, -> { where(state: "open") }, class_name: ScopeMomentPost, foreign_key: owner_id
    has_many :wanted_posts, -> { where(state: ScopeMomentOwner::WANTED_STATE) }, class_name: ScopeMomentPost, foreign_key: owner_id
    has_many :given_posts, ->(posts : Grant::Query::Builder(ScopeMomentPost)) { posts.where(state: "open") }, class_name: ScopeMomentPost, foreign_key: owner_id
    has_one :open_badge, -> { where(state: "open") }, class_name: ScopeMomentBadge, foreign_key: owner_id
    belongs_to :open_favorite, -> { where(state: "open") }, class_name: ScopeMomentPost, foreign_key: favorite_id, optional: true
    has_many :open_linked_posts, -> { where(state: "open") }, class_name: ScopeMomentPost, through: :links, source: :post
    has_many :open_links, -> { where(state: "open") }, class_name: ScopeMomentLink, foreign_key: owner_id
    has_many :posts_of_open_links, class_name: ScopeMomentPost, through: :open_links, source: :post
  end
{% end %}

module AssociationScopeMoments
  enum Call
    Joins
    LeftJoins
    EagerLoad
    Associated
    Missing
  end

  enum Moment
    MainFile
    Request
    AfterTheEnd
  end

  # The moves: a main file that starts a server goes on to requests and stays there, any other comes to its end.
  ROUTES = {
    server: {Moment::MainFile, Moment::Request},
    script: {Moment::MainFile, Moment::AfterTheEnd},
  }

  # The associations, each with the number of rows in its scope for owner 1, 2 and 3.
  # `prepare` gives owners rows outside the scope too. Without the scope the answers differ, except
  # for left_joins over a belongs_to, which gives the same owners either way.
  ROWS_IN_SCOPE = {
    open_posts:          StaticArray[2_u8, 0_u8, 0_u8], # a plain scope
    wanted_posts:        StaticArray[2_u8, 0_u8, 0_u8], # a constant of the model
    given_posts:         StaticArray[2_u8, 0_u8, 0_u8], # a scope with an argument
    open_badge:          StaticArray[1_u8, 0_u8, 0_u8], # has_one
    open_favorite:       StaticArray[1_u8, 0_u8, 0_u8], # belongs_to
    open_linked_posts:   StaticArray[2_u8, 0_u8, 1_u8], # through:, its own scope
    posts_of_open_links: StaticArray[2_u8, 1_u8, 0_u8], # through:, the scope of its first step
  }

  # The links of each owner: left_joins keeps a link whose post is outside the scope.
  LINKS = StaticArray[3_u8, 1_u8, 1_u8]

  FOUND_RULE = "A scope is found at every moment, from the first line of the main file on."

  RULES = {
    Call::Joins      => "joins gives an owner once for each row in the scope.",
    Call::LeftJoins  => "left_joins gives an owner once for each row in the scope, each link without one, and at least once.",
    Call::EagerLoad  => "eager_load gives every owner once, with the rows in the scope.",
    Call::Associated => "where.associated gives the owners with a row in the scope.",
    Call::Missing    => "where.missing gives the owners without a row in the scope.",
  }

  alias Question = {Moment, Call, Symbol}

  # What the rules say to *call* on *association*: the owners, and for eager_load each with its number of rows.
  def self.expected(call : Call, association : Symbol) : String
    owners = ROWS_IN_SCOPE[association].to_a.map_with_index(1) do |rows, owner|
      case call
      in .joins?      then [owner.to_s] * rows
      in .left_joins? then [owner.to_s] * {rows, association == :open_linked_posts ? LINKS[owner - 1] : 1_u8}.max
      in .eager_load? then ["#{owner}:#{rows}"]
      in .associated? then rows > 0 ? [owner.to_s] : [] of String
      in .missing?    then rows > 0 ? [] of String : [owner.to_s]
      end
    end
    owners.flatten.join(' ')
  end

  # What Grant says to the same question, or the class and message of its error.
  def self.ask(call : Call, association : Symbol) : String
    case call
    in .joins?      then ids(ScopeMomentOwner.joins(association))
    in .left_joins? then ids(ScopeMomentOwner.left_joins(association))
    in .eager_load?
      ScopeMomentOwner.eager_load(association).order(:id).to_a.join(' ') do |owner|
        rows = owner.get_loaded_association(association)
        "#{owner.id}:#{rows.is_a?(Array) ? rows.size : (rows ? 1 : 0)}"
      end
    in .associated? then ids(ScopeMomentOwner.where.associated(association))
    in .missing?    then ids(ScopeMomentOwner.where.missing(association))
    end
  rescue error : ArgumentError
    "ArgumentError: #{error.message}"
  end

  private def self.ids(owners : Grant::Query::Builder(ScopeMomentOwner)) : String
    owners.order(:id).to_a.join(' ', &.id)
  end

  # Yields every call with every association. One pair is left out: how eager_load reads the
  # rows behind a scoped first step of through: is decided in its own loader, not here.
  def self.each(& : Call, Symbol ->) : Nil
    Call.each do |call|
      ROWS_IN_SCOPE.each_key do |association|
        yield call, association unless call.eager_load? && association == :posts_of_open_links
      end
    end
  end

  # The answer the block has to each question on *route*, in the order of its moments.
  def self.walk(route : Symbol, & : Moment, Call, Symbol -> String) : Hash(Question, String)
    answers = {} of Question => String
    ROUTES[route].each do |moment|
      each { |call, association| answers[{moment, call, association}] = yield moment, call, association }
    end
    answers
  end

  # Each broken rule with the questions that break it and their answers.
  def self.broken_rules(answers : Hash(Question, String)) : Hash(String, Array(String))
    broken = {} of String => Array(String)
    answers.each do |question, answer|
      _, call, association = question
      next if answer == (expected = expected(call, association))
      rule = answer.includes?("it is not registered") ? FOUND_RULE : RULES[call]
      (broken[rule] ||= [] of String) << "#{question.join(' ')}: #{answer.inspect}, not #{expected.inspect}"
    end
    broken
  end

  # Makes the tables and the rows that ROWS_IN_SCOPE counts.
  def self.prepare : Nil
    {% for model in %w[Post Badge Link Owner] %} ScopeMoment{{ model.id }}.migrator.drop_and_create
    {% end %}
    open, closed = {"open", "closed"}.map { |state| ScopeMomentPost.create!(state: state).id }
    {open, closed, nil}.each { |favorite| ScopeMomentOwner.create!(favorite_id: favorite) }
    {1_i64 => %w[open closed open], 2_i64 => %w[closed]}.each do |owner, states|
      states.each { |state| ScopeMomentPost.create!(owner_id: owner, state: state) }
      states.first(2).each { |state| ScopeMomentBadge.create!(owner_id: owner, state: state) }
    end
    {
      {1_i64, open, "open"}, {1_i64, closed, "open"}, {1_i64, open, "closed"},
      {2_i64, closed, "open"}, {3_i64, open, "closed"},
    }.each { |owner, post, state| ScopeMomentLink.create!(owner_id: owner, post_id: post, state: state) }
  end

  def self.remove : Nil
    {% for model in %w[Post Badge Link Owner] %} ScopeMoment{{ model.id }}.migrator.drop
    {% end %}
  end
end
