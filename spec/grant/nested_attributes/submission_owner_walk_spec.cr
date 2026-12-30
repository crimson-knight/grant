require "../../support/test_connection"

# Issues #757, #758, #759 and #760: when a submitted record belongs to which
# owner, and until when.
#
# From three ways to start, every order of the moves up to a length runs on a
# real record: submissions, a reset, a parent given by the caller, saves,
# transactions and savepoints that stay or roll back, copies. `Expected` is a
# plain list of who submitted what; it knows the four decisions and nothing of
# Grant. The parent and the children are walked one after the other, because no
# move of one reads what the other holds.
module SubmissionOwnerWalk
  DATABASE = "submission_owner_walk"
  # SQLite answers in memory, from a database of the walk's own. A server gets
  # the shorter walk, on the connection of the run.
  IN_MEMORY = {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" }}
  # The most moves in a path.
  LONGEST = IN_MEMORY ? 5 : 3

  RULE_LINK     = "#757: a dropped submission leaves the link of before it"
  RULE_NEWEST   = "#758: the newest submission is stored once, after a rollback too"
  RULE_OWNER    = "#759: update_only looks at the owner at the moment of the save"
  RULE_COPY     = "#760: a copy has no submission and the original keeps its own"
  NO_COVER      = "Associated record not found for update_only nested attributes"
  MOST_FAILURES = 10

  class Pub < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_pubs
    column id : Int64, primary: true
    column name : String?
  end

  class Note < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_notes
    column id : Int64, primary: true
    column book_id : Int64?
    column name : String?
  end

  class Cover < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_covers
    column id : Int64, primary: true
    column book_id : Int64?
    column name : String?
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
  class Trial
    getter expected : Expected
    getter wrong : String? = nil
    @book : Book
    @made = 0

    def initialize(start : Start)
      {% for model in %w(Note Cover Book Pub) %}
        {{ model.id }}.clear
      {% end %}
      @expected = Expected.new(start)
      pub = Pub.create!(name: "Original")
      @book = Book.new
      @book.pub = pub unless start.stored_without_pub?
      @book.save! unless start.new?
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
      Book.transaction(requires_new: true) do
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
      when .new_pub?   then @book.pub_attributes = {name: name}
      when .edit_pub?  then @book.pub_attributes = {id: @book.pub_id, name: name}
      when .reset_pub? then @book.reset_pub
      when .give_pub?  then @book.pub = Pub.create!(name: name)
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

    private def copy(copy : Book, link : String?, move : Move) : Nil
      differ("#{RULE_COPY}, #{move}", copy.nested_attributes_data, NO_SUBMISSION)
      differ("#{RULE_COPY}, #{move}", copy.pub.try(&.name), link)
      differ("#{RULE_COPY}, #{move}", copy.save, true)
      compare(RULE_COPY, move)
    end

    private def compare(rule : String, move : Move) : Nil
      pubs = Pub.order(id: :asc).to_a
      books = Book.order(id: :asc).to_a
      places = books.map(&.id)
      names = {pubs.map(&.name), books.map { |book| pubs.find { |pub| pub.id == book.pub_id }.try(&.name) },
               Note.order(id: :asc).to_a.map { |note| {places.index(note.book_id), note.name} },
               Cover.order(id: :asc).to_a.map { |cover| {places.index(cover.book_id), cover.name} }}
      differ("#{rule}, after #{move}", names, expected.names)
    end

    private def differ(rule : String, actual, wanted) : Nil
      @wrong ||= "#{rule}: #{actual}, not #{wanted}" unless actual == wanted
    end
  end

  class Walk
    getter cases = 0_u32
    getter failures = [] of String

    def initialize(@moves : Array(Move), @longest : Int32)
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
      trial = Trial.new(start)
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
    {% for model in %w(Pub Note Cover Book) %}
      {{ model.id }}.migrator.drop_and_create
    {% end %}
    yield
    {% for model in %w(Pub Note Cover Book) %}
      {{ model.id }}.migrator.drop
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

  it "gives back only the link of a submission that waits, while there is no key" do
    Rules::Link.values.select { |link| Rules.gives_back?(link, false) }.should eq([Rules::Link::Waiting])
    Rules::Link.values.select { |link| Rules.gives_back?(link, true) }.should be_empty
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
    { {"a parent", SubmissionOwnerWalk::PARENT_MOVES, 49_884_u32, 966_u32}, {"children", SubmissionOwnerWalk::CHILD_MOVES, 32_290_u32, 727_u32} }.each do |name, moves, cases, cases_on_a_server|
      it "keeps the four decisions for #{name}", tags: "walk757" do
        SubmissionOwnerWalk.with_tables do
          started = Time.instant
          walk = SubmissionOwnerWalk::Walk.new(moves, SubmissionOwnerWalk::LONGEST).run
          STDERR.puts "#{name}: #{walk.cases} cases, #{(Time.instant - started).total_seconds.round(1)} s" if ENV["WALK_REPORT"]?
          walk.failures.should be_empty
          walk.cases.should eq(SubmissionOwnerWalk::IN_MEMORY ? cases : cases_on_a_server)
        end
      end
    end
  end
end
