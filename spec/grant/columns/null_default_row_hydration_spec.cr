require "../../spec_helper"

# Issue #186: a NULL in a nilable column that declares a default made the row
# reader return early, so every column after it loaded as nil. A stored NULL
# loads as nil (a default initializes new records only), and every later column
# loads its stored value. These specs read rows back through the public API and
# assert every column.

class Issue186Author < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_authors

  column id : Int64, primary: true
  column pen_name : String?

  has_many :posts, class_name: Issue186Post, foreign_key: author_id
end

# The model from the report: a defaulted nilable column followed by others.
class Issue186Post < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_posts

  column id : Int64, primary: true
  column status : String? = "draft"
  column title : String?
  column author_id : Int64?
end

# Writes every column on save, so whatever a load leaves in a column is written
# back. `priority` is read through a converter (Int16).
class Issue186FullWritePost < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_full_write_posts

  partial_updates false

  column id : Int64, primary: true
  column status : String? = "draft"
  column priority : Int16? = 5
  column title : String?
end

# Writes every column on save. `priority` comes after the NULL column and has
# its own default, which a load must not put in place of the stored value.
class Issue186LaterDefaultPost < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_later_default_posts

  partial_updates false

  column id : Int64, primary: true
  column status : String? = "draft"
  column title : String?
  column priority : Int32? = 5
end

# Writes every column on save. The Money column comes before the NULL column;
# its amount and currency are composed after every column is read.
class Issue186MoneyFirstEntry < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_money_first_entries

  partial_updates false

  column id : Int64, primary: true
  column fee : Grant::Money?, precision: 10, scale: 2, currency: "USD"
  column status : String? = "draft"
end

# One nilable column per supported scalar type, each with a default.
class Issue186DefaultedRow < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_defaulted_rows

  column id : Int64, primary: true
  column text_value : String? = "fallback"
  column int32_value : Int32? = 7
  column int64_value : Int64? = 70
  column float64_value : Float64? = 1.5
  column float32_value : Float32? = 2.5
  column true_flag : Bool? = true
  column false_flag : Bool? = false
  column small_value : Int16? = 3 # read through a converter
  column time_value : Time? = Time.utc(2020, 1, 1)
end

# The same columns with no defaults.
class Issue186PlainRow < Grant::Base
  connection {{ env("CURRENT_ADAPTER") || "sqlite" }}
  table issue186_plain_rows

  column id : Int64, primary: true
  column text_value : String?
  column int32_value : Int32?
  column int64_value : Int64?
  column float64_value : Float64?
  column float32_value : Float32?
  column true_flag : Bool?
  column false_flag : Bool?
  column small_value : Int16?
  column time_value : Time?
end

# A stored value a spec expects to read back with raw SQL; nil means NULL.
alias Issue186ExpectedValue = (String | Int32)?

ISSUE186_STORED_TIME = Time.utc(2024, 5, 6, 7, 8, 9)

# The value each matrix column holds before one of them is set to NULL.
ISSUE186_STORED_VALUES = {
  "text_value"    => "stored",
  "int32_value"   => 11,
  "int64_value"   => 110_i64,
  "float64_value" => 3.25,
  "float32_value" => 4.5_f32,
  "true_flag"     => false,
  "false_flag"    => true,
  "small_value"   => 12_i16,
  "time_value"    => ISSUE186_STORED_TIME,
} of String => Grant::Columns::Type

# The value each column of a new defaulted record starts with.
ISSUE186_DEFAULT_VALUES = {
  "text_value"    => "fallback",
  "int32_value"   => 7,
  "int64_value"   => 70_i64,
  "float64_value" => 1.5,
  "float32_value" => 2.5_f32,
  "true_flag"     => true,
  "false_flag"    => false,
  "small_value"   => 3_i16,
  "time_value"    => Time.utc(2020, 1, 1),
} of String => Grant::Columns::Type

private def issue186_create_defaulted_row : Issue186DefaultedRow
  Issue186DefaultedRow.create!(
    text_value: "stored", int32_value: 11, int64_value: 110_i64,
    float64_value: 3.25, float32_value: 4.5_f32, true_flag: false,
    false_flag: true, small_value: 12_i16, time_value: ISSUE186_STORED_TIME)
end

private def issue186_create_plain_row : Issue186PlainRow
  Issue186PlainRow.create!(
    text_value: "stored", int32_value: 11, int64_value: 110_i64,
    float64_value: 3.25, float32_value: 4.5_f32, true_flag: false,
    false_flag: true, small_value: 12_i16, time_value: ISSUE186_STORED_TIME)
end

# Sets *columns* of one row to NULL behind the model's back, as another writer
# or a migration would.
private def issue186_set_null(model_class, id : Int64, columns : Array(String)) : Nil
  assignments = columns.map { |column_name| "#{model_class.quote(column_name)} = NULL" }.join(", ")
  model_class.connection.execute(
    "UPDATE #{model_class.quoted_table_name} SET #{assignments} WHERE #{model_class.quote("id")} = #{id}")
end

# Counts the rows with *id* whose stored values match *conditions* (column name
# to expected value, nil meaning NULL), read straight from the database.
private def issue186_count_matching_rows(model_class, id : Int64, conditions : Hash(String, Issue186ExpectedValue)) : Int64
  list_of_tests = conditions.map do |column_name, expected|
    quoted_column = model_class.quote(column_name)
    if expected.nil?
      "#{quoted_column} IS NULL"
    elsif expected.is_a?(String)
      "#{quoted_column} = '#{expected}'"
    else
      "#{quoted_column} = #{expected}"
    end
  end
  sql = "SELECT COUNT(*) FROM #{model_class.quoted_table_name} WHERE #{model_class.quote("id")} = #{id} AND #{list_of_tests.join(" AND ")}"
  model_class.adapter.open do |db|
    db.query_one(sql, as: Int64)
  end
end

private def issue186_insert_reported_row(title : String, author_id : Int64? = nil) : Int64
  post = Issue186Post.create!(title: title, author_id: author_id)
  issue186_set_null(Issue186Post, post.id.not_nil!, ["status"])
  post.id.not_nil!
end

private def issue186_assert_reported_row(post : Issue186Post, title : String) : Nil
  post.status.should be_nil
  post.title.should eq(title)
end

describe "issue #186: a NULL in a nilable column with a default" do
  before_each do
    Issue186Author.migrator.drop_and_create
    Issue186Post.migrator.drop_and_create
    Issue186FullWritePost.migrator.drop_and_create
    Issue186DefaultedRow.migrator.drop_and_create
    Issue186PlainRow.migrator.drop_and_create
    Issue186LaterDefaultPost.migrator.drop_and_create
    Issue186MoneyFirstEntry.migrator.drop_and_create
  end

  describe "the reported model" do
    it "loads nil there and every later column through first!" do
      author = Issue186Author.create!(pen_name: "Ana")
      id = issue186_insert_reported_row("Hello", author.id)

      post = Issue186Post.first!
      post.id.should eq(id)
      issue186_assert_reported_row(post, "Hello")
      post.author_id.should eq(author.id)
    end

    it "loads every column through find! and a where chain" do
      id = issue186_insert_reported_row("Hello")

      issue186_assert_reported_row(Issue186Post.find!(id), "Hello")
      issue186_assert_reported_row(Issue186Post.where(id: id).select.first, "Hello")
      issue186_assert_reported_row(Issue186Post.find_by!(title: "Hello"), "Hello")
    end

    it "loads every column through find_by_sql and raw_all" do
      id = issue186_insert_reported_row("Hello")
      sql = "SELECT * FROM #{Issue186Post.quoted_table_name}"

      issue186_assert_reported_row(Issue186Post.find_by_sql(sql).first, "Hello")
      issue186_assert_reported_row(Issue186Post.raw_all.first, "Hello")
      Issue186Post.raw_all.first.id.should eq(id)
    end

    it "loads every selected column when select names a subset" do
      issue186_insert_reported_row("Hello")

      post = Issue186Post.select(:id, :status, :title).first!
      issue186_assert_reported_row(post, "Hello")
    end

    it "loads every column on reload" do
      post = Issue186Post.create!(title: "Hello")
      issue186_set_null(Issue186Post, post.id.not_nil!, ["status"])

      post.reload
      issue186_assert_reported_row(post, "Hello")
    end

    it "loads every column of eager-loaded records" do
      author = Issue186Author.create!(pen_name: "Ana")
      issue186_insert_reported_row("First", author.id)
      issue186_insert_reported_row("Second", author.id)

      loaded_author = Issue186Author.includes(:posts).where(id: author.id).select.first
      list_of_posts = loaded_author.posts.to_a.sort_by!(&.id.not_nil!)
      list_of_posts.map(&.title).should eq(["First", "Second"])
      list_of_posts.map(&.status).should eq([nil, nil])
      list_of_posts.map(&.author_id).should eq([author.id, author.id])
    end

    it "loads every column of each row in batches" do
      issue186_insert_reported_row("First")
      issue186_insert_reported_row("Second")

      list_of_titles = [] of String?
      Issue186Post.find_each(batch_size: 1) do |post|
        post.status.should be_nil
        list_of_titles << post.title
      end
      list_of_titles.should eq(["First", "Second"])
    end

    it "keeps the stored NULL and every other column when a model with partial updates saves a loaded row" do
      author = Issue186Author.create!(pen_name: "Ana")
      id = issue186_insert_reported_row("Hello", author.id)

      Issue186Post.find!(id).save!

      conditions = {"status" => nil, "title" => "Hello", "author_id" => author.id.not_nil!.to_i32} of String => Issue186ExpectedValue
      issue186_count_matching_rows(Issue186Post, id, conditions).should eq(1)
    end

    it "keeps the stored NULLs and every other column when a model that writes every column saves a loaded row" do
      post = Issue186FullWritePost.create!(title: "Hello")
      id = post.id.not_nil!
      issue186_set_null(Issue186FullWritePost, id, ["status", "priority"])

      loaded = Issue186FullWritePost.find!(id)
      {loaded.status, loaded.priority, loaded.title}.should eq({nil, nil, "Hello"})
      loaded.save!

      conditions = {"status" => nil, "priority" => nil, "title" => "Hello"} of String => Issue186ExpectedValue
      issue186_count_matching_rows(Issue186FullWritePost, id, conditions).should eq(1)
    end

    it "loads a later column's stored value, not its default, and a full-row save keeps it" do
      post = Issue186LaterDefaultPost.create!(title: "Hello", priority: 9)
      id = post.id.not_nil!
      issue186_set_null(Issue186LaterDefaultPost, id, ["status"])

      loaded = Issue186LaterDefaultPost.find!(id)
      {loaded.status, loaded.title, loaded.priority}.should eq({nil, "Hello", 9})
      loaded.save!

      conditions = {"status" => nil, "title" => "Hello", "priority" => 9} of String => Issue186ExpectedValue
      issue186_count_matching_rows(Issue186LaterDefaultPost, id, conditions).should eq(1)
    end

    it "loads a Money column declared before the NULL column, and a full-row save keeps it" do
      fee = Grant::Money.new(Grant::Decimal128.parse("12.30"), "USD")
      entry = Issue186MoneyFirstEntry.create!(fee: fee)
      id = entry.id.not_nil!
      issue186_set_null(Issue186MoneyFirstEntry, id, ["status"])

      loaded = Issue186MoneyFirstEntry.find!(id)
      {loaded.fee, loaded.status}.should eq({fee, nil})
      loaded.save!

      Issue186MoneyFirstEntry.find!(id).fee.should eq(fee)
      issue186_count_matching_rows(Issue186MoneyFirstEntry, id, {"status" => nil} of String => Issue186ExpectedValue).should eq(1)
    end

    it "writes the default when the application assigns it to a loaded NULL" do
      id = issue186_insert_reported_row("Hello")

      loaded = Issue186Post.find!(id)
      loaded.status = "draft"
      loaded.save!

      conditions = {"status" => "draft", "title" => "Hello"} of String => Issue186ExpectedValue
      issue186_count_matching_rows(Issue186Post, id, conditions).should eq(1)
    end

    it "gives a new record the default for plain and converter columns" do
      Issue186Post.new.status.should eq("draft")
      fresh = Issue186FullWritePost.new
      {fresh.status, fresh.priority}.should eq({"draft", 5_i16})

      created = Issue186FullWritePost.create!(title: "Hello")
      conditions = {"status" => "draft", "priority" => 5, "title" => "Hello"} of String => Issue186ExpectedValue
      issue186_count_matching_rows(Issue186FullWritePost, created.id.not_nil!, conditions).should eq(1)
    end
  end

  describe "the column matrix" do
    column_names = ISSUE186_STORED_VALUES.keys
    positions = {"first" => column_names.first, "middle" => column_names[column_names.size // 2], "last" => column_names.last}

    it "starts a new record with every default" do
      fresh = Issue186DefaultedRow.new
      column_names.each do |column_name|
        {column_name, fresh.read_attribute(column_name)}.should eq({column_name, ISSUE186_DEFAULT_VALUES[column_name]})
      end
    end

    column_names.each do |null_column|
      position_label = positions.key_for?(null_column).try { |label| " (#{label} column)" } || ""

      it "reads every column when #{null_column} is NULL with a default#{position_label}" do
        row = issue186_create_defaulted_row
        issue186_set_null(Issue186DefaultedRow, row.id.not_nil!, [null_column])

        loaded = Issue186DefaultedRow.find!(row.id)
        loaded.id.should eq(row.id)
        column_names.each do |column_name|
          expected = column_name == null_column ? nil : ISSUE186_STORED_VALUES[column_name]
          {column_name, loaded.read_attribute(column_name)}.should eq({column_name, expected})
        end
      end

      it "reads every column when #{null_column} is NULL with no default#{position_label}" do
        row = issue186_create_plain_row
        issue186_set_null(Issue186PlainRow, row.id.not_nil!, [null_column])

        loaded = Issue186PlainRow.find!(row.id)
        loaded.id.should eq(row.id)
        column_names.each do |column_name|
          expected = column_name == null_column ? nil : ISSUE186_STORED_VALUES[column_name]
          {column_name, loaded.read_attribute(column_name)}.should eq({column_name, expected})
        end
      end
    end

    it "reads every column when the first, middle and last columns are all NULL" do
      chosen_columns = positions.values
      row = issue186_create_defaulted_row
      issue186_set_null(Issue186DefaultedRow, row.id.not_nil!, chosen_columns)

      loaded = Issue186DefaultedRow.find!(row.id)
      column_names.each do |column_name|
        expected = chosen_columns.includes?(column_name) ? nil : ISSUE186_STORED_VALUES[column_name]
        {column_name, loaded.read_attribute(column_name)}.should eq({column_name, expected})
      end
    end

    it "reads every row of a result when each row has a NULL in a different column" do
      list_of_ids = column_names.map do |null_column|
        row = issue186_create_defaulted_row
        issue186_set_null(Issue186DefaultedRow, row.id.not_nil!, [null_column])
        row.id.not_nil!
      end

      loaded_rows = Issue186DefaultedRow.order(:id).select
      loaded_rows.map(&.id).should eq(list_of_ids)
      loaded_rows.each_with_index do |loaded, row_index|
        column_names.each do |column_name|
          expected = column_name == column_names[row_index] ? nil : ISSUE186_STORED_VALUES[column_name]
          {loaded.id, column_name, loaded.read_attribute(column_name)}.should eq({loaded.id, column_name, expected})
        end
      end
    end
  end
end
