require "../../support/test_connection"

# Issues #757, #758, #759 and #760: when a submitted record belongs to which
# owner, and until when.
#
# From three ways to start, every order of the moves up to a length runs on a
# real record: submissions, edits and removals of a child by its id, a reset, a
# parent given by the caller, saves, transactions and savepoints that stay or
# roll back, copies. A second walk starts inside a transaction that has saved a
# submission already, so it reaches the longer orders. `Expected` is a
# plain list of who submitted what; it knows the four decisions and nothing of
# Grant. The parent and the children are walked one after the other, because no
# move of one reads what the other holds.
#
# The parent is walked once for each moment at which its key can become known:
# by the database at the save, by the app before the save, and in
# `after_initialize`. For each of them the book is kept, reset, copied with `dup`
# and `clone`, and rolled back.
module SubmissionOwnerWalk
  DATABASE = "submission_owner_walk"
  # SQLite answers in memory, from a database of the walk's own. A server gets
  # the shorter walk, on the connection of the run.
  IN_MEMORY = {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" }}
  # The most moves in a path, and after a beginning that is given.
  LONGEST       = IN_MEMORY ? 5_u32 : 3_u32
  LONGEST_AFTER = IN_MEMORY ? 4_u32 : 3_u32

  RULE_LINK     = "#757: a dropped submission leaves the link of before it"
  RULE_NEWEST   = "#758: the newest submission is stored once, after a rollback too"
  RULE_OWNER    = "#759: update_only looks at the owner at the moment of the save"
  RULE_COPY     = "#760: a copy has no submission and the original keeps its own"
  NO_COVER      = "Associated record not found for update_only nested attributes"
  MOST_FAILURES = 10_u32

  # When the key of a submitted publisher becomes known.
  enum KeyKnown : UInt8
    ByDatabase
    # The form gives a code, and the book is linked by it.
    ByApp
    AfterInitialize
  end

  class Pub < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_pubs
    column id : Int64, primary: true
    column name : String?

    def self.form_fields(name : String) : Hash(String, String)
      {"name" => name}
    end

    def link_key : String
      id.to_s
    end
  end

  class CodePub < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_code_pubs
    column id : Int64, primary: true
    column code : String?
    column name : String?

    def self.form_fields(name : String) : Hash(String, String)
      {"name" => name, "code" => "code of #{name}"}
    end

    def link_key : String
      code.to_s
    end
  end

  class BuiltPub < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_built_pubs
    column id : String, primary: true, auto: false
    column name : String?
    after_initialize :give_key

    # Counts up, so the rows have the order in which they were built.
    class_property last_key = 0_u32

    def self.form_fields(name : String) : Hash(String, String)
      {"name" => name}
    end

    def link_key : String
      id.to_s
    end

    private def give_key : Nil
      return if read_attribute("id")
      self.id = (BuiltPub.last_key += 1).to_s.rjust(10, '0')
    end
  end

  class Note < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_notes
    column id : Int64, primary: true
    column book_id : Int64?
    column name : String?
    # An edit by id leaves it out, so it shows whether the child kept it.
    column origin : String?
  end

  class Cover < Grant::Base
    connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
    table owner_walk_covers
    column id : Int64, primary: true
    column book_id : Int64?
    column name : String?
    # An edit by id leaves it out, so it shows whether the child kept it.
    column origin : String?
  end

  {% for book in [{"Book", "Pub", "Int64?"}, {"CodeBook", "CodePub", "String?"}, {"BuiltBook", "BuiltPub", "String?"}] %}
    class {{ book[0].id }} < Grant::Base
      connection {{ (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" ? "submission_owner_walk" : env("CURRENT_ADAPTER") }}
      table {{ "owner_walk_#{book[0].underscore.id}s".id }}
      column id : Int64, primary: true
      belongs_to :pub, class_name: {{ book[1].id }}, foreign_key: pub_key : {{ book[2].id }}, {% if book[1] == "CodePub" %} primary_key: :code, {% end %} optional: true
      has_many :notes, class_name: Note, foreign_key: :book_id
      has_one :cover, class_name: Cover, foreign_key: :book_id
      accepts_nested_attributes_for pub : {{ book[1].id }}
      accepts_nested_attributes_for notes : Note, allow_destroy: true
      accepts_nested_attributes_for cover : Cover, update_only: true, allow_destroy: true
      enable_nested_saves
    end
  {% end %}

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
    # The last note of the book, by its id.
    EditNote
    DropNote
    Cover
    # The cover that is there, by its id.
    EditCover
    Save
    Dup
    Clone
    Begin
    Commit
    RollBack
  end

  SHARED       = [Move::Save, Move::Dup, Move::Clone, Move::Begin, Move::Commit, Move::RollBack]
  PARENT_MOVES = [Move::NewPub, Move::EditPub, Move::ResetPub, Move::GivePub] + SHARED
  CHILD_MOVES  = [Move::Notes, Move::NoNotes, Move::EditNote, Move::DropNote, Move::Cover, Move::EditCover] + SHARED
  MOST_OPEN    = 2_u32
  # The orders that the issues and the review of this change describe.
  ISSUE_ORDERS = [
    [Move::Begin, Move::NewPub, Move::Save, Move::EditPub, Move::RollBack],
    [Move::Begin, Move::NewPub, Move::Save, Move::EditPub, Move::Save, Move::RollBack],
    [Move::Begin, Move::Notes, Move::Save, Move::EditNote, Move::RollBack],
    [Move::Begin, Move::Notes, Move::Save, Move::EditNote, Move::Save, Move::RollBack],
    [Move::Begin, Move::Cover, Move::Save, Move::EditCover, Move::RollBack],
    [Move::Begin, Move::Cover, Move::Save, Move::EditCover, Move::Save, Move::RollBack],
  ]
  # What happens to the book after a submission: it is kept, reset, copied, rolled
  # back, and edited after a reset before it is rolled back.
  OWNER_ORDERS = [
    [Move::NewPub, Move::Save],
    [Move::NewPub, Move::ResetPub],
    [Move::NewPub, Move::Dup],
    [Move::NewPub, Move::Clone],
    [Move::Begin, Move::NewPub, Move::Save, Move::RollBack],
  ]
  OWNER_ORDERS_AFTER = [
    [Move::Begin, Move::NewPub, Move::Save, Move::RollBack],
    [Move::Begin, Move::NewPub, Move::Save, Move::RollBack, Move::ResetPub],
    [Move::Begin, Move::NewPub, Move::Save, Move::RollBack, Move::Dup],
    [Move::Begin, Move::NewPub, Move::Save, Move::RollBack, Move::Clone],
    [Move::Begin, Move::NewPub, Move::Save, Move::ResetPub, Move::EditPub, Move::RollBack],
  ]
  NO_SUBMISSION = {} of String => Array(Hash(String, Grant::Columns::Type))

  # One submitted record, and the row it became, if any.
  class Submitted
    getter name : String
    property row : UInt32?

    def initialize(@name : String, @row : UInt32? = nil)
    end
  end

  # One child, whatever becomes of its row.
  class Child
    property row : UInt32?
  end

  # What a list says about one child: its fields, or that it goes. Without a
  # child it is about the one that is there at the save.
  class Item
    getter name : String
    getter? drops : Bool
    property? done = false
    # True when a save made the child for this item.
    property? made = false
    property child : Child?
    property origin : String?

    def initialize(@name : String, @child : Child?, @origin : String? = nil, @drops : Bool = false)
    end
  end

  alias List = Array(Item)
  alias ChildRow = {UInt32, UInt32, String, String?}

  # Both tables of names and links, as a transaction would keep them.
  record Tables, pubs : Hash(UInt32, String), books : Hash(UInt32, UInt32?), notes : Array(ChildRow), covers : Array(ChildRow) do
    def copy : Tables
      Tables.new(pubs.dup, books.dup, notes.dup, covers.dup)
    end
  end

  # What was submitted for one association with children: the list of now, and
  # the lists that each open transaction has stored, oldest first.
  class Submissions
    property list = List.new
    @stored = [] of Array(List)

    def begin : Nil
      @stored << [] of List
    end

    def commit : Nil
      inner = @stored.pop
      @stored.last?.try(&.concat(inner))
    end

    # Notes the list of now once a save has *stored* the last of it.
    def note_stored(stored : Bool) : Nil
      @stored.last?.try(&.<<(list)) if stored && list.all?(&.done?)
    end

    # What was stored is submitted again. A list about a child that an earlier
    # one made keeps that one and all since; else the newest list stands alone.
    def roll_back : Nil
      lists = @stored.pop
      return if lists.empty?
      lists.each(&.each(&.done = false))
      lists << list unless lists.last.same?(list)
      kept = lists.size - 1
      (0...lists.size).reverse_each do |maker|
        kept = {kept, maker}.min if (maker + 1...lists.size).any? { |later| later >= kept && lists[later].any? { |item| about(item, lists[maker]) } }
      end
      @list = lists[kept..].reduce { |earlier, newer| join(earlier, newer) }
    end

    private def join(earlier : List, newer : List) : List
      joined = earlier.dup
      newer.each do |item|
        place = item.child ? earlier.index { |other| other.child.same?(item.child) } : earlier.index { |other| other.same?(earlier.last) }
        if place && !item.made?
          item.child = joined[place].child
          item.origin ||= joined[place].origin
          joined[place] = item
        else
          joined << item
        end
      end
      joined
    end

    # The child of *earlier* that a save made there and that *item* is about.
    private def about(item : Item, earlier : List) : Child?
      return if item.made?
      child = item.child
      return earlier.select(&.made?).last?.try(&.child) unless child
      child if earlier.any? { |other| other.made? && other.child.same?(child) }
    end
  end

  # What must be there, told from the decisions alone. Rows have numbers of
  # their own, because a server does not reuse the ids of a rolled back row.
  class Expected
    getter tables : Tables
    getter? reports_no_cover = false
    # The links that the book had, the last one last.
    @links : Array(UInt32?)
    # The publisher that was submitted last and was not dropped since.
    @pub : Submitted?
    @notes = Submissions.new
    @cover = Submissions.new
    @children = {} of UInt32 => Child
    @book : UInt32? = nil
    @open = [] of Tables
    @last_row = 1_u32

    def initialize(start : Start, @key : KeyKnown)
      @tables = Tables.new({1_u32 => "Original"}, {} of UInt32 => UInt32?, [] of ChildRow, [] of ChildRow)
      @links = [start.stored_without_pub? ? nil : 1_u32] of UInt32?
      unless start.new?
        @book = 1_u32
        @tables.books[1_u32] = @links.last
      end
    end

    private def next_row : UInt32
      @last_row += 1
    end

    # The row of the publisher that the book points at now.
    def pub_row : UInt32?
      if pub = @pub
        return pub.row
      end
      @links.last
    end

    def book_is_new? : Bool
      @book.nil?
    end

    # The link of a copy: a publisher that waits stays with the original.
    def copied_link : UInt32?
      pub_row || @links.last
    end

    def copied_link_name : String?
      copied_link.try { |row| tables.pubs[row] }
    end

    # The last child of the book in *rows*.
    private def child_in(rows : Array(ChildRow)) : Child?
      return unless book = @book
      rows.reverse_each.find { |row| row[1] == book }.try { |row| @children[row[0]] }
    end

    def allows?(move : Move, open : UInt32) : Bool
      case move
      when .edit_pub?               then !pub_row.nil? || (@key.after_initialize? && !@pub.nil?)
      when .give_pub?               then open.zero?
      when .edit_note?, .drop_note? then !child_in(tables.notes).nil?
      when .edit_cover?             then !child_in(tables.covers).nil?
      when .begin?                  then open < MOST_OPEN
      when .commit?                 then open > 0
      when .roll_back?              then open > 0
      when .clone?                  then !book_is_new?
      else                               true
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
      in .notes?      then @notes.list = [Item.new("#{name}a", Child.new, "new"), Item.new("#{name}b", Child.new, "new")]
      in .no_notes?   then @notes.list = List.new
      in .edit_note?  then @notes.list = [Item.new(name, child_in(tables.notes))]
      in .drop_note?  then @notes.list = [Item.new(name, child_in(tables.notes), drops: true)]
      in .cover?      then @cover.list = [Item.new(name, nil, name)]
      in .edit_cover? then @cover.list = [Item.new(name, child_in(tables.covers))]
      in .save?       then save
      in .dup?        then tables.books[next_row] = copied_link
      in .clone?      then @book.try { |book| tables.books[book] = copied_link }
      in .begin?
        @open << tables.copy
        {@notes, @cover}.each(&.begin)
      in .commit?
        @open.pop
        {@notes, @cover}.each(&.commit)
      in .roll_back?
        @tables = @open.pop
        # Whatever has no row now is submitted and not stored.
        forget_lost_rows
        {@notes, @cover}.each(&.roll_back)
      end
    end

    private def forget_lost_rows : Nil
      @links.select! { |row| row.nil? || tables.pubs.has_key?(row) }
      @pub.try { |pub| pub.row = nil unless tables.pubs.has_key?(pub.row) }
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
      @reports_no_cover = false
      {({@notes, tables.notes}), ({@cover, tables.covers})}.each do |submissions, rows|
        waiting = submissions.list.reject(&.done?)
        waiting.each { |item| store(item, rows, book, was_new) }
        submissions.note_stored(!waiting.empty?)
      end
    end

    private def store(item : Item, rows : Array(ChildRow), book : UInt32, was_new : Bool) : Nil
      child = item.child ||= was_new ? Child.new : child_in(rows)
      return @reports_no_cover = true unless child
      item.done = true
      index = rows.index { |row| row[0] == child.row }
      if item.drops?
        rows.delete_at(index) if index
      elsif index
        rows[index] = {rows[index][0], book, item.name, item.origin || rows[index][3]}
      else
        row = child.row = next_row
        item.made = true
        @children[row] = child
        rows << {row, book, item.name, item.origin}
      end
    end

    # The names of the publishers, of each book's publisher, and of each child
    # with the place of its book and its origin.
    def names
      places = tables.books.keys
      {tables.pubs.values, tables.books.values.map { |row| row.try { |pub| tables.pubs[pub] } },
       tables.notes.map { |row| {places.index!(row[1]), row[2], row[3]} }, tables.covers.map { |row| {places.index!(row[1]), row[2], row[3]} }}
    end
  end

  # One book that goes a path of moves, beside what is expected of it.
  class Trial(BookType, PubType)
    getter expected : Expected
    getter wrong : String? = nil
    @book : BookType
    @made = 0_u32

    # What the first broken rule says, if any.
    def self.wrong(start : Start, key : KeyKnown, path : Array(Move)) : String?
      trial = new(start, key)
      trial.follow(path, 0_u32)
      trial.wrong
    end

    def initialize(start : Start, key : KeyKnown)
      {% for model in %w(Note Cover BookType PubType) %}
        {{ model.id }}.clear
      {% end %}
      @expected = Expected.new(start, key)
      pub = create_pub("Original")
      @book = BookType.new
      @book.pub = pub unless start.stored_without_pub?
      @book.save! unless start.new?
    end

    private def create_pub(name : String) : PubType
      PubType.new.tap { |pub| pub.set_attributes(PubType.form_fields(name)).save! }
    end

    # Makes the moves from *position* on, up to the end of the transaction that
    # is open there. Gives the position after it.
    def follow(path : Array(Move), position : UInt32) : UInt32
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

    private def transact(path : Array(Move), position : UInt32) : UInt32
      expected.make(Move::Begin, "")
      after = position
      BookType.transaction(requires_new: true) do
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
      last_note = Note.where(book_id: @book.id).order(id: :desc).first.try(&.id) if move.edit_note? || move.drop_note?
      expected.make(move, name)
      case move
      when .new_pub?    then @book.pub_attributes = PubType.form_fields(name)
      when .edit_pub?   then @book.pub_attributes = {id: @book.pub.try(&.id), name: name}
      when .reset_pub?  then @book.reset_pub
      when .give_pub?   then @book.pub = create_pub(name)
      when .notes?      then @book.notes_attributes = [{name: "#{name}a", origin: "new"}, {name: "#{name}b", origin: "new"}]
      when .no_notes?   then @book.notes_attributes = [] of Hash(String, String)
      when .edit_note?  then @book.notes_attributes = {id: last_note, name: name}
      when .drop_note?  then @book.notes_attributes = {"id" => last_note, "name" => name, "_destroy" => true}
      when .cover?      then @book.cover_attributes = {name: name, origin: name}
      when .edit_cover? then @book.cover_attributes = {id: Cover.find_by!(book_id: @book.id).id, name: name}
      when .save?
        differ("#{RULE_NEWEST}: save", @book.save, true)
        differ(RULE_OWNER, @book.errors.map(&.message), expected.reports_no_cover? ? [NO_COVER] : [] of String)
        compare(RULE_NEWEST, move)
      when .dup?   then copy(@book.dup, link, move)
      when .clone? then copy(@book.clone, link, move)
      end
      differ("#{RULE_LINK}, #{move}", @book.pub.try(&.name), link) if move.reset_pub?
    end

    private def copy(copy : BookType, link : String?, move : Move) : Nil
      differ("#{RULE_COPY}, #{move}", copy.nested_attributes_data, NO_SUBMISSION)
      differ("#{RULE_COPY}, #{move}", copy.pub.try(&.name), link)
      differ("#{RULE_COPY}, #{move}", copy.save, true)
      compare(RULE_COPY, move)
    end

    private def compare(rule : String, move : Move) : Nil
      pubs = PubType.order(id: :asc).to_a
      books = BookType.order(id: :asc).to_a
      places = books.map(&.id)
      names = {pubs.map(&.name), books.map { |book| linked_name(book, pubs) },
               Note.order(id: :asc).to_a.map { |note| {places.index(note.book_id), note.name, note.origin} },
               Cover.order(id: :asc).to_a.map { |cover| {places.index(cover.book_id), cover.name, cover.origin} }}
      differ("#{rule}, after #{move}", names, expected.names)
    end

    # A link without a row is another answer than no link.
    private def linked_name(book : BookType, pubs : Array(PubType)) : String?
      return if book.pub_key.nil?
      pub = pubs.find { |candidate| candidate.link_key == book.pub_key.to_s }
      pub ? pub.name : "no row for #{book.pub_key}"
    end

    private def differ(rule : String, actual, wanted) : Nil
      @wrong ||= "#{rule}: #{actual}, not #{wanted}" unless actual == wanted
    end
  end

  class Walk
    getter cases = 0_u32
    getter failures = [] of String
    # The paths of `ISSUE_ORDERS`, and the ones about the owner, that were tried.
    getter issue_orders = Set(Array(Move)).new
    getter owner_orders = Set(Array(Move)).new

    def initialize(@key : KeyKnown, @moves : Array(Move), @beginning : Array(Move), more : UInt32)
      @longest = @beginning.size.to_u32 + more
    end

    def run : self
      Start.each do |start|
        expected = Expected.new(start, @key)
        next unless @beginning.each_with_index.all? { |move, index| expected.allows?(move, 0_u32).tap { expected.make(move, "#{index}") } }
        extend_path(start, @beginning.dup, expected, @beginning.count(&.begin?).to_u32)
      end
      self
    end

    # Tries every path that ends with its transactions closed, and two saves
    # after it. The plain list alone decides which moves say something. The last
    # move of a path may be the one that ends a transaction.
    private def extend_path(start : Start, path : Array(Move), expected : Expected, open : UInt32) : Nil
      check(start, path) if open.zero? && !path.empty?
      return if path.size >= @longest

      @moves.each do |move|
        # A path that cannot close its transactions any more is no case.
        still_open = move.begin? ? open + 1 : (move.commit? || move.roll_back?) && open > 0 ? open - 1 : open
        next if path.size + 1 + still_open > @longest
        now = Expected.new(start, @key)
        path.each_with_index { |earlier, index| now.make(earlier, "#{index}") }
        next unless now.allows?(move, open)
        now.make(move, "#{path.size}")
        path << move
        extend_path(start, path, now, still_open)
        path.pop
      end
    end

    private def check(start : Start, path : Array(Move)) : Nil
      return if failures.size >= MOST_FAILURES
      @cases += 1
      issue_orders << path.dup if ISSUE_ORDERS.includes?(path)
      owner_orders << path.dup if OWNER_ORDERS.includes?(path) || OWNER_ORDERS_AFTER.includes?(path)
      moves = path + [Move::Save, Move::Save]
      wrong = case @key
              in .by_database?      then Trial(Book, Pub).wrong(start, @key, moves)
              in .by_app?           then Trial(CodeBook, CodePub).wrong(start, @key, moves)
              in .after_initialize? then Trial(BuiltBook, BuiltPub).wrong(start, @key, moves)
              end
      failures << "#{start}, key #{@key}: #{path.join(", ")}: #{wrong}" if wrong
    end
  end

  def self.with_tables(& : ->) : Nil
    if IN_MEMORY
      Grant::ConnectionRegistry.establish_connection(database: DATABASE, adapter: Grant::Adapter::Sqlite,
        url: "sqlite3::memory:", pool_size: 1, initial_pool_size: 1, max_idle_pool_size: 1)
    else
      TestConnection.ensure_registered
    end
    {% for model in %w(Pub CodePub BuiltPub Note Cover Book CodeBook BuiltBook) %}
      {{ model.id }}.migrator.drop_and_create
    {% end %}
    yield
    {% for model in %w(Pub CodePub BuiltPub Note Cover Book CodeBook BuiltBook) %}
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

  it "gives back only the link of a submission that waits, while the record has the submitted key" do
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

  it "updates only for a stored owner, and leaves nothing to remove of a child that a rollback took back" do
    { {true, false}, {true, true}, {false, false}, {false, true} }.map { |update_only, for_new| Rules.updates_only?(update_only, for_new) }.should eq({true, false, false, false})
    { {true, false}, {true, true}, {false, false}, {false, true} }.map { |update_only, continues| Rules.removes_current?(update_only, continues) }.should eq({true, false, false, false})
  end

  it "keeps the newest list, and every list from the maker of an edited child on" do
    cases = 0_u32
    (1..4).each do |size|
      # For each list the maker it names: none, or any list before it.
      Indexable.each_cartesian(Array.new(size) { |place| [nil.as(UInt32?)] + (0...place).map(&.to_u32.as(UInt32?)) }) do |created_in|
        wanted = (0...size).to_a.reverse.find! { |first| (first...size).none? { |place| created_in[place].try(&.<(first)) } }
        Rules.first_list_kept(created_in.to_a).should eq(wanted)
        cases += 1
      end
    end
    cases.should eq(33_u32)
  end

  it "answers which child an entry stands for" do
    answers = [] of Rules::Target
    Indexable.each_cartesian([[true, false], [true, false], [true, false]]) { |(key, update_only, one)| answers << Rules.target(key, update_only, one) }
    another, named = Rules::Target::Another, Rules::Target::Named
    answers.should eq([named, named, named, named, Rules::Target::Only, Rules::Target::First, another, another])
  end
end

describe Grant::NestedAttributes do
  describe "who a submitted record belongs to, in every order of the moves" do
    parent, children = SubmissionOwnerWalk::PARENT_MOVES, SubmissionOwnerWalk::CHILD_MOVES
    by_database, by_app, built = SubmissionOwnerWalk::KeyKnown::ByDatabase, SubmissionOwnerWalk::KeyKnown::ByApp, SubmissionOwnerWalk::KeyKnown::AfterInitialize
    nothing = [] of SubmissionOwnerWalk::Move
    saved_pub = [SubmissionOwnerWalk::Move::Begin, SubmissionOwnerWalk::Move::NewPub, SubmissionOwnerWalk::Move::Save]
    longest, after, on_a_server = SubmissionOwnerWalk::LONGEST, SubmissionOwnerWalk::LONGEST_AFTER, !SubmissionOwnerWalk::IN_MEMORY
    # The other two keys take the same decisions, so their paths are one move shorter.
    shorter = {longest - 1, 3_u32}.max
    { {"a parent", by_database, parent, nothing, longest, 1_u32, 55_336_u32, 1_036_u32},
     {"children", by_database, children, nothing, longest, 2_u32, 39_876_u32, 802_u32},
     {"a parent that a transaction has saved", by_database, parent, saved_pub, after, 2_u32, 7_062_u32, 791_u32},
     {"notes that a transaction has saved", by_database, children, [SubmissionOwnerWalk::Move::Begin, SubmissionOwnerWalk::Move::Notes, SubmissionOwnerWalk::Move::Save], after, 2_u32, 12_113_u32, 1_127_u32},
     {"a cover that a transaction has saved", by_database, children, [SubmissionOwnerWalk::Move::Begin, SubmissionOwnerWalk::Move::Cover, SubmissionOwnerWalk::Move::Save], after, 2_u32, 7_190_u32, 794_u32},
     {"a parent with a key that the app gives", by_app, parent, nothing, shorter, 0_u32, 7_483_u32, 1_036_u32},
     {"a saved parent with a key that the app gives", by_app, parent, saved_pub, after, 2_u32, 7_062_u32, 791_u32},
     {"a parent with a key from after_initialize", built, parent, nothing, shorter, 0_u32, 8_025_u32, 1_083_u32},
     {"a saved parent with a key from after_initialize", built, parent, saved_pub, after, 2_u32, 7_826_u32, 849_u32},
    }.each do |name, key, moves, beginning, more, issue_orders, cases, cases_on_a_server|
      it "keeps the four decisions for #{name}", tags: "walk757" do
        SubmissionOwnerWalk.with_tables do
          started = Time.instant
          walk = SubmissionOwnerWalk::Walk.new(key, moves, beginning, more).run
          STDERR.puts "#{name}: #{walk.cases} cases, #{(Time.instant - started).total_seconds.round(1)} s" if ENV["WALK_REPORT"]?
          walk.failures.should be_empty
          walk.issue_orders.size.should eq(issue_orders) if !on_a_server || !beginning.empty?
          if moves == parent
            wanted = beginning.empty? ? SubmissionOwnerWalk::OWNER_ORDERS : SubmissionOwnerWalk::OWNER_ORDERS_AFTER
            (wanted.reject { |order| order.size > beginning.size + more } - walk.owner_orders.to_a).should be_empty
          end
          walk.cases.should eq(on_a_server ? cases_on_a_server : cases)
        end
      end
    end
  end
end
