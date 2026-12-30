require "../../support/test_connection"

# Issues #757, #758, #759, #760 and #766: when a submitted record belongs to
# which owner, and until when.
#
# From three ways to start, every order of the moves up to a length runs on a
# real record: submissions, a reset, a parent given by the caller, saves,
# transactions and savepoints that stay or roll back, copies. `Expected` is a
# plain list of who submitted what; it knows the four decisions and nothing of
# Grant. The parent and the children are walked one after the other, because no
# move of one reads what the other holds. The same walk runs with foreign keys
# of one, two and three columns. Beside a key of several columns stand records
# of other owners, one for every set of key columns that they share with it.
module SubmissionOwnerWalk
  DATABASE = "submission_owner_walk"
  # SQLite answers in memory, from a database of the walk's own. A server gets
  # the shorter walk, on the connection of the run.
  IN_MEMORY = {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" }}

  RULE_LINK     = "#757: a dropped submission leaves the link of before it"
  RULE_NEWEST   = "#758: the newest submission is stored once, after a rollback too"
  RULE_OWNER    = "#759: update_only looks at the owner at the moment of the save"
  RULE_COPY     = "#760: a copy has no submission and the original keeps its own"
  NO_COVER      = "Associated record not found for update_only nested attributes"
  RULE_KEY      = "#766: a record of an owner that shares some key columns stays as it was"
  MOST_FAILURES = 10

  alias Fields = Hash(String, Grant::Columns::Type)

  # What the walk asks of every model: its own key and the key it links to, as
  # texts; the fields of a key that the caller gives; and its rows, those of
  # the other owners apart.
  macro keyed(own, link)
    def self.key(number : Int32) : Fields
      {% if own.size == 1 %}
        Fields.new
      {% else %}
        Fields{ {% for column in own %} {{ column }} => {% if column == own.last %} number.to_i64 {% else %} 1_i64 {% end %}, {% end %} }
      {% end %}
    end

    def own_text : String
      ([{% for column in own %} {{ column.id }}, {% end %}] of Grant::Columns::Type).join('-')
    end

    def link_text : String
      ([{% for column in link %} {{ column.id }}, {% end %}] of Grant::Columns::Type).join('-')
    end
  end

  macro alone
    def self.in_order : Array(self)
      order(id: :asc).to_a
    end

    def self.others : Array(String)
      [] of String
    end

    def self.clear_walked : Nil
      clear
    end
  end

  # Rows with a key given by the caller are told apart by when they came.
  macro among_others
    column name : String?
    column came : Int64?
    before_create :count_in

    class_property last_came = 0_i64

    private def count_in : Nil
      self.came = self.class.last_came += 1
    end

    def self.in_order : Array(self)
      where("name IS NULL OR name NOT LIKE 'Other%'").order(came: :asc).to_a
    end

    def self.others : Array(String)
      where("name LIKE 'Other%'").order(came: :asc).to_a.map { |other| "#{other.name} #{other.own_text} #{other.link_text}" }
    end

    def self.clear_walked : Nil
      where("name IS NULL OR name NOT LIKE 'Other%'").delete_all
    end
  end

  class Pub < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_pubs
    column id : Int64, primary: true
    column name : String?
    SubmissionOwnerWalk.keyed(["id"], [] of String)
    SubmissionOwnerWalk.alone
  end

  class Note < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_notes
    column id : Int64, primary: true
    column book_id : Int64?
    column name : String?
    SubmissionOwnerWalk.keyed(["id"], ["book_id"])
    SubmissionOwnerWalk.alone
  end

  class Cover < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_covers
    column id : Int64, primary: true
    column book_id : Int64?
    column name : String?
    SubmissionOwnerWalk.keyed(["id"], ["book_id"])
    SubmissionOwnerWalk.alone
  end

  class Book < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_books
    column id : Int64, primary: true
    belongs_to :pub, class_name: Pub, foreign_key: pub_id : Int64?, optional: true
    has_many :notes, class_name: Note, foreign_key: :book_id
    has_one :cover, class_name: Cover, foreign_key: :book_id
    accepts_nested_attributes_for pub : Pub
    accepts_nested_attributes_for notes : Note
    accepts_nested_attributes_for cover : Cover, update_only: true
    enable_nested_saves
    SubmissionOwnerWalk.keyed(["id"], ["pub_id"])
    SubmissionOwnerWalk.alone
  end

  {% for size, columns in {"Two" => %w(shop number), "Three" => %w(shop part number)} %}
    {% books = columns.map { |column| "book_#{column.id}" } %}
    {% pubs = columns.map { |column| "pub_#{column.id}" } %}

    class Pub{{ size.id }} < Grant::Base
      connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
      table owner_walk_pubs_{{ size.id.downcase }}
      {% for column in columns %}
        column {{ column.id }} : Int64, primary: true, auto: false
      {% end %}
      include Grant::CompositePrimaryKey
      composite_primary_key {{ columns.map(&.id).splat }}
      SubmissionOwnerWalk.keyed({{ columns }}, [] of String)
      SubmissionOwnerWalk.among_others
    end

    {% for child in %w(Note Cover) %}
      class {{ child.id }}{{ size.id }} < Grant::Base
        connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
        table owner_walk_{{ child.id.downcase }}s_{{ size.id.downcase }}
        column id : Int64, primary: true
        {% for column in books %}
          column {{ column.id }} : Int64?
        {% end %}
        SubmissionOwnerWalk.keyed(["id"], {{ books }})
        SubmissionOwnerWalk.among_others
      end
    {% end %}

    class Book{{ size.id }} < Grant::Base
      connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
      table owner_walk_books_{{ size.id.downcase }}
      {% for column in columns %}
        column {{ column.id }} : Int64, primary: true, auto: false
        column pub_{{ column.id }} : Int64?
      {% end %}
      include Grant::CompositePrimaryKey
      composite_primary_key {{ columns.map(&.id).splat }}
      belongs_to :pub, class_name: Pub{{ size.id }}, foreign_key: { {{ pubs.splat }} }
      has_many :notes, class_name: Note{{ size.id }}, foreign_key: { {{ books.splat }} }
      has_one :cover, class_name: Cover{{ size.id }}, foreign_key: { {{ books.splat }} }
      accepts_nested_attributes_for pub : Pub{{ size.id }}
      accepts_nested_attributes_for notes : Note{{ size.id }}
      accepts_nested_attributes_for cover : Cover{{ size.id }}, update_only: true
      enable_nested_saves
      SubmissionOwnerWalk.keyed({{ columns }}, {{ pubs }})
      SubmissionOwnerWalk.among_others
    end

    # One record of each kind for every set of key columns that it shares with
    # the first book or the first publisher: none, some, but not all.
    def self.store_others(book : Book{{ size.id }}.class) : Nil
      ((1 << {{ columns.size }}) - 1).times do |shared|
        parts = Array(Int64).new({{ columns.size }}) { |index| shared.bit(index) == 1 ? 1_i64 : 9_i64 }
        fields = Fields{"name" => "Other#{shared}"}
        own = fields.merge({{ columns }}.zip(parts).to_h)
        link = fields.merge({{ books }}.zip(parts).to_h)
        {% for model, given in {"Pub" => "own", "Book" => "own", "Note" => "link", "Cover" => "link"} %}
          {{ model.id }}{{ size.id }}.new.set_attributes({{ given.id }}).save!
        {% end %}
      end
    end
  {% end %}

  def self.store_others(book : Book.class) : Nil
  end

  enum Start : UInt8
    # A new book that the caller gave the first publisher.
    New
    Stored
    StoredWithoutPub
  end

  enum Move : UInt8
    NewPub
    EditPub
    ResetPub
    GivePub
    Notes
    NoNotes
    Cover
    Save
    Dup
    Clone
    Begin
    Commit
    RollBack
  end

  SHARED        = [Move::Save, Move::Dup, Move::Clone, Move::Begin, Move::Commit, Move::RollBack]
  PARENT_MOVES  = [Move::NewPub, Move::EditPub, Move::ResetPub, Move::GivePub] + SHARED
  CHILD_MOVES   = [Move::Notes, Move::NoNotes, Move::Cover] + SHARED
  MOST_OPEN     = 2
  NO_SUBMISSION = {} of String => Array(Hash(String, Grant::Columns::Type))

  # One submitted record, and the row it became, if any.
  class Submitted
    getter name : String
    property row : Int32?

    def initialize(@name : String, @row : Int32? = nil)
    end
  end

  # Both tables of names and links, as a transaction would keep them.
  record Tables, pubs : Hash(Int32, String), books : Hash(Int32, Int32?), notes : Array({Int32, Int32, String}),
    covers : Array({Int32, Int32, String}) do
    def copy : Tables
      Tables.new(pubs.dup, books.dup, notes.dup, covers.dup)
    end
  end

  # What must be there, told from the decisions alone. Rows have numbers of
  # their own, because a server does not reuse the ids of a rolled back row.
  class Expected
    getter tables : Tables
    getter? reports_no_cover = false
    # The links that the book had, the last one last.
    @links : Array(Int32?)
    # The publisher that was submitted last and was not dropped since.
    @pub : Submitted?
    # The lists that were submitted last.
    @notes = [] of Submitted
    @cover : Submitted?
    @book : Int32? = nil
    @open = [] of Tables
    @last_row = 1

    def initialize(start : Start)
      @tables = Tables.new({1 => "Original"}, {} of Int32 => Int32?, [] of {Int32, Int32, String}, [] of {Int32, Int32, String})
      @links = [start.stored_without_pub? ? nil : 1] of Int32?
      unless start.new?
        @book = 1
        @tables.books[1] = @links.last
      end
    end

    private def next_row : Int32
      @last_row += 1
    end

    # The row of the publisher that the book points at now.
    def pub_row : Int32?
      if pub = @pub
        return pub.row
      end
      @links.last
    end

    def book_is_new? : Bool
      @book.nil?
    end

    # The link of a copy: a publisher that waits stays with the original.
    def copied_link : Int32?
      pub_row || @links.last
    end

    def copied_link_name : String?
      copied_link.try { |row| tables.pubs[row] }
    end

    def allows?(move : Move, open : Int32) : Bool
      case move
      when .edit_pub?  then !pub_row.nil?
      when .give_pub?  then open.zero?
      when .begin?     then open < MOST_OPEN
      when .commit?    then open > 0
      when .roll_back? then open > 0
      when .clone?     then !book_is_new?
      else                  true
      end
    end

    def make(move : Move, name : String) : Nil
      case move
      in .new_pub?  then @pub = Submitted.new(name)
      in .edit_pub? then @pub = Submitted.new(name, pub_row)
      in .reset_pub?
        # A stored publisher is a link of the book by now.
        @pub = nil
      in .give_pub?
        row = next_row
        tables.pubs[row] = name
        @pub = nil
        @links << row
      in .notes?    then @notes = [Submitted.new("#{name}a"), Submitted.new("#{name}b")]
      in .no_notes? then @notes = [] of Submitted
      in .cover?    then @cover = Submitted.new(name)
      in .save?     then save
      in .dup?      then tables.books[next_row] = copied_link
      in .clone?    then @book.try { |book| tables.books[book] = copied_link }
      in .begin?    then @open << tables.copy
      in .commit?   then @open.pop
      in .roll_back?
        @tables = @open.pop
        # Whatever has no row now is submitted and not stored.
        forget_lost_rows
      end
    end

    private def forget_lost_rows : Nil
      @links.select! { |row| row.nil? || tables.pubs.has_key?(row) }
      @pub.try { |pub| pub.row = nil unless tables.pubs.has_key?(pub.row) }
      @notes.each { |note| note.row = nil unless tables.notes.any? { |row| row[0] == note.row } }
      @cover.try { |cover| cover.row = nil unless tables.covers.any? { |row| row[0] == cover.row && row[2] == cover.name } }
      @book = nil unless tables.books.has_key?(@book)
    end

    private def save : Nil
      was_new = @book.nil?
      if pub = @pub
        row = pub.row ||= next_row
        tables.pubs[row] = pub.name
        @links << row
      end
      book = @book ||= next_row
      tables.books[book] = pub_row
      @notes.each do |note|
        next if note.row
        row = note.row = next_row
        tables.notes << {row, book, note.name}
      end
      save_cover(book, was_new)
    end

    private def save_cover(book : Int32, was_new : Bool) : Nil
      @reports_no_cover = false
      return unless cover = @cover
      return if cover.row
      if was_new
        row = cover.row = next_row
        tables.covers << {row, book, cover.name}
      elsif index = tables.covers.index { |row| row[1] == book }
        row = tables.covers[index][0]
        cover.row = row
        tables.covers[index] = {row, book, cover.name}
      else
        @reports_no_cover = true
      end
    end

    # The names of the publishers, of each book's publisher, and of each child
    # with the place of its book.
    def names
      places = tables.books.keys
      {tables.pubs.values, tables.books.values.map { |row| row.try { |pub| tables.pubs[pub] } },
       tables.notes.map { |row| {places.index!(row[1]), row[2]} }, tables.covers.map { |row| {places.index!(row[1]), row[2]} }}
    end
  end

  # One book that goes a path of moves, beside what is expected of it.
  class Trial(BookModel, PubModel, NoteModel, CoverModel)
    getter expected : Expected
    getter wrong : String? = nil
    @book : BookModel
    @made = 0

    def initialize(start : Start, @others : Array(Array(String)))
      {% for model in %w(Note Cover Book Pub) %}
        {{ model.id }}Model.clear_walked
      {% end %}
      @expected = Expected.new(start)
      pub = stored_pub("Original", 1)
      @book = BookModel.new
      @book.set_attributes(BookModel.key(1))
      @book.pub = pub unless start.stored_without_pub?
      @book.save! unless start.new?
    end

    private def stored_pub(name : String, number : Int32) : PubModel
      pub = PubModel.new
      pub.set_attributes(PubModel.key(number).merge({"name" => name}))
      pub.save!
      pub
    end

    # Makes the moves from *position* on, up to the end of the transaction that
    # is open there. Gives the position after it.
    def follow(path : Array(Move), position : Int32) : Int32
      while position < path.size
        move = path[position]
        position += 1
        return position if move.commit? || move.roll_back?
        if move.begin?
          position = transact(path, position)
        else
          make(move)
        end
      end
      position
    end

    private def transact(path : Array(Move), position : Int32) : Int32
      expected.make(Move::Begin, "")
      after = position
      BookModel.transaction(requires_new: true) do
        after = follow(path, position)
        raise Grant::Transaction::Rollback.new if path[after - 1].roll_back?
      end
      ending = path[after - 1]
      expected.make(ending, "")
      compare(RULE_NEWEST, ending)
      after
    end

    def make(move : Move) : Nil
      name = "#{move}#{@made += 1}"
      link = expected.copied_link_name
      expected.make(move, name)
      case move
      when .new_pub?   then @book.pub_attributes = PubModel.key(@made + 10).merge({"name" => name})
      when .edit_pub?  then @book.pub_attributes = {id: @book.link_text, name: name}
      when .reset_pub? then @book.reset_pub
      when .give_pub?  then @book.pub = stored_pub(name, @made + 10)
      when .notes?     then @book.notes_attributes = [{name: "#{name}a"}, {name: "#{name}b"}]
      when .no_notes?  then @book.notes_attributes = [] of Hash(String, String)
      when .cover?     then @book.cover_attributes = {name: name}
      when .save?
        differ("#{RULE_NEWEST}: save", @book.save, true)
        differ(RULE_OWNER, @book.errors.map(&.message), expected.reports_no_cover? ? [NO_COVER] : [] of String)
        compare(RULE_NEWEST, move)
      when .dup?   then copy(@book.dup, link, move)
      when .clone? then copy(@book.clone, link, move)
      end
      differ("#{RULE_LINK}, #{move}", @book.pub.try(&.name), link) if move.reset_pub?
    end

    private def copy(copy : BookModel, link : String?, move : Move) : Nil
      differ("#{RULE_COPY}, #{move}", copy.nested_attributes_data, NO_SUBMISSION)
      differ("#{RULE_COPY}, #{move}", copy.pub.try(&.name), link)
      copy.set_attributes(BookModel.key(@made + 10)) if move.dup?
      differ("#{RULE_COPY}, #{move}", copy.save, true)
      compare(RULE_COPY, move)
    end

    private def compare(rule : String, move : Move) : Nil
      pubs = PubModel.in_order
      books = BookModel.in_order
      places = books.map(&.own_text)
      names = {pubs.map(&.name), books.map { |book| pubs.find { |pub| pub.own_text == book.link_text }.try(&.name) },
               NoteModel.in_order.map { |note| {places.index(note.link_text), note.name} },
               CoverModel.in_order.map { |cover| {places.index(cover.link_text), cover.name} }}
      differ("#{RULE_KEY}, after #{move}", [PubModel.others, BookModel.others, NoteModel.others, CoverModel.others], @others)
      differ("#{rule}, after #{move}", names, expected.names)
    end

    private def differ(rule : String, actual, wanted) : Nil
      @wrong ||= "#{rule}: #{actual}, not #{wanted}" unless actual == wanted
    end
  end

  class Walk(BookModel, PubModel, NoteModel, CoverModel)
    getter cases = 0_u32
    getter failures = [] of String
    @others : Array(Array(String))

    def initialize(@moves : Array(Move), @longest : Int32)
      @others = [PubModel.others, BookModel.others, NoteModel.others, CoverModel.others]
    end

    def run : self
      Start.each { |start| extend_path(start, [] of Move, Expected.new(start), 0) }
      self
    end

    # Tries every path that ends with its transactions closed, and two saves
    # after it. The plain list alone decides which moves say something.
    private def extend_path(start : Start, path : Array(Move), expected : Expected, open : Int32) : Nil
      check(start, path) if open.zero? && !path.empty?
      return if path.size + open >= @longest

      @moves.each do |move|
        now = Expected.new(start)
        path.each_with_index { |earlier, index| now.make(earlier, "#{index}") }
        next unless now.allows?(move, open)
        path << move
        extend_path(start, path, now, open + (move.begin? ? 1 : (move.commit? || move.roll_back?) ? -1 : 0))
        path.pop
      end
    end

    private def check(start : Start, path : Array(Move)) : Nil
      return if failures.size >= MOST_FAILURES
      @cases += 1
      trial = Trial(BookModel, PubModel, NoteModel, CoverModel).new(start, @others)
      trial.follow(path + [Move::Save, Move::Save], 0)
      trial.wrong.try { |wrong| failures << "#{start}: #{path.join(", ")}: #{wrong}" }
    end
  end

  def self.with_tables(& : ->) : Nil
    if IN_MEMORY
      Grant::ConnectionRegistry.establish_connection(database: DATABASE, adapter: Grant::Adapter::Sqlite,
        url: "sqlite3::memory:", pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
    else
      TestConnection.ensure_registered
    end
    {% for size in ["", "Two", "Three"] %}
      {% for model in %w(Pub Note Cover Book) %}
        {{ model.id }}{{ size.id }}.migrator.drop_and_create
      {% end %}
      store_others(Book{{ size.id }})
    {% end %}
    yield
    {% for size in ["", "Two", "Three"] %}
      {% for model in %w(Pub Note Cover Book) %}
        {{ model.id }}{{ size.id }}.migrator.drop
      {% end %}
    {% end %}
  ensure
    Grant::ConnectionRegistry.remove_connection(DATABASE, :primary) if IN_MEMORY
  end
end

private alias Rules = Grant::NestedAttributes::Ownership

describe Grant::NestedAttributes::Ownership do
  it "answers for a link after a submission and after a save" do
    Rules::Link.values.map { |link| Rules.after_submission(link, true) }.uniq!.should eq([Rules::Link::Waiting])
    Rules::Link.values.map { |link| Rules.after_submission(link, false) }.should eq([Rules::Link::Caller, Rules::Link::Waiting, Rules::Link::Stored, Rules::Link::Caller])
    Rules::Link.values.map { |link| Rules.after_save(link) }.should eq([Rules::Link::Caller, Rules::Link::Stored, Rules::Link::Stored, Rules::Link::Dropped])
  end

  it "gives back only the link of a submission that waits, while the key is the one it left" do
    Rules::Link.values.select { |link| Rules.gives_back?(link, true) }.should eq([Rules::Link::Waiting])
    Rules::Link.values.select { |link| Rules.gives_back?(link, false) }.should be_empty
    # A key of up to three columns: the same only when all of them are.
    (1..3).each do |size|
      left = Array(Grant::Columns::Type).new(size) { |index| index.zero? ? nil : 1_i64 }
      submitted = Grant::NestedAttributes::SubmittedLink.new(:waiting, left, left)
      (1 << size).times do |changed|
        key = left.map_with_index { |value, index| changed.bit(index) == 1 ? 2_i64.as(Grant::Columns::Type) : value }
        submitted.gives_back?(key).should eq(changed.zero?)
      end
    end
  end

  it "answers for every link after a rollback" do
    Rules::Link.each do |link|
      Indexable.each_cartesian([[true, false], [true, false]]) do |(holds_submitted, loaded)|
        wanted = if link.dropped?
                   Rules::Outcome::Before
                 elsif link.waiting? || link.stored? || holds_submitted
                   Rules::Outcome::Submission
                 else
                   loaded ? Rules::Outcome::Given : Rules::Outcome::Before
                 end
        Rules.after_rollback(link, holds_submitted, loaded).should eq(wanted)
      end
    end
  end

  it "updates only for a stored owner, and brings back only a list that nothing replaced" do
    { {true, false}, {true, true}, {false, false}, {false, true} }.map { |update_only, for_new| Rules.updates_only?(update_only, for_new) }.should eq({true, false, false, false})
    { {false, false}, {true, false}, {false, true}, {true, true} }.map { |newer, dropped| Rules.waits_again?(newer, dropped) }.should eq({true, false, false, false})
  end
end

describe Grant::NestedAttributes do
  describe "who a submitted record belongs to, in every order of the moves" do
    # The most moves in a path, and the cases: in memory and on a server.
    {% for size, walks in {
                            ""      => { {5, 3}, {49_884, 966}, {32_290, 727} },
                            "Two"   => { {4, 3}, {6_843, 966}, {4_750, 727} },
                            "Three" => { {3, 3}, {966, 966}, {727, 727} },
                          } %}
      { {"a parent", SubmissionOwnerWalk::PARENT_MOVES, {{ walks[1] }}}, {"children", SubmissionOwnerWalk::CHILD_MOVES, {{ walks[2] }}} }.each do |name, moves, cases|
        it "keeps the decisions for #{name} with a foreign key of {{ size.empty? ? "one column".id : "#{size.id.downcase} columns".id }}", tags: "walk757" do
          SubmissionOwnerWalk.with_tables do
            started = Time.instant
            longest = {{ walks[0] }}[SubmissionOwnerWalk::IN_MEMORY ? 0 : 1]
            walk = SubmissionOwnerWalk::Walk(SubmissionOwnerWalk::Book{{ size.id }}, SubmissionOwnerWalk::Pub{{ size.id }}, SubmissionOwnerWalk::Note{{ size.id }}, SubmissionOwnerWalk::Cover{{ size.id }}).new(moves, longest).run
            STDERR.puts "#{name}, key {{ size.id }}: #{walk.cases} cases, #{(Time.instant - started).total_seconds.round(1)} s" if ENV["WALK_REPORT"]?
            walk.failures.should be_empty
            walk.cases.should eq(cases[SubmissionOwnerWalk::IN_MEMORY ? 0 : 1])
          end
        end
      end
    {% end %}
  end
end
