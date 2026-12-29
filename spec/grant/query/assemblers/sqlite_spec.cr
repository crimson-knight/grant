require "../spec_helper"

{% if (env("CURRENT_ADAPTER") || "sqlite").id == "pg" ||
        (env("CURRENT_ADAPTER") || "sqlite").id == "sqlite" ||
        (env("CURRENT_ADAPTER") || "sqlite").id == "mysql" %}
  describe Grant::Query::Assembler::Sqlite(Model) do
    around_each { |example| with_legacy_implicit_order(example) }

    context "count" do
      it "counts for where/count queries" do
        sql = "select count(*) from table where \"name\" = ?"
        sqlite_builder.where(name: "bob").assembler.count.raw_sql.should match ignore_whitespace sql
      end

      it "simple counts" do
        sql = "select count(*) from table"
        sqlite_builder.assembler.count.raw_sql.should match ignore_whitespace sql
      end

      it "adds group_by fields for where/count queries" do
        sql = "select count(*) from table where \"name\" = ? group by name"
        sqlite_builder.where(name: "bob").group_by(:name).assembler.count.raw_sql.should match ignore_whitespace sql
      end
    end

    context "group_by" do
      it "adds group_by for select query" do
        sql = "select #{query_fields} from table group by name"
        sqlite_builder.group_by(:name).raw_sql.should match ignore_whitespace sql
      end

      it "adds multiple group_by for select query" do
        sql = "select #{query_fields} from table group by name, age"
        sqlite_builder.group_by([:name, :age]).raw_sql.should match ignore_whitespace sql
      end

      it "adds chain of group_by for select query" do
        sql = "select #{query_fields} from table group by id, name, age order by id desc"
        sqlite_builder.group_by(:id).group_by([:name, :age]).raw_sql.should match ignore_whitespace sql
      end
    end

    context "where" do
      it "properly numbers fields" do
        sql = "select #{query_fields} from table where \"name\" = ? and \"age\" = ? order by id desc"
        query = sqlite_builder.where(name: "bob", age: "23")
        query.raw_sql.should match ignore_whitespace sql

        assembler = query.assembler
        assembler.where
        assembler.numbered_parameters.should eq ["bob", "23"]
      end

      it "property defines IN query" do
        sql = "SELECT #{query_fields} FROM table WHERE \"date_completed\" IS NULL AND \"status\" IN (?,?) ORDER BY id DESC"
        query = sqlite_builder.where(date_completed: nil, status: ["outstanding", "in_progress"])
        query.raw_sql.should match ignore_whitespace sql

        assembler = query.assembler
        assembler.where
        assembler.numbered_parameters.should eq ["outstanding", "in_progress"]
      end

      it "property defines IN query with numbers" do
        sql = "SELECT #{query_fields} FROM table WHERE \"date_completed\" IS NULL AND \"id\" IN (?,?) ORDER BY id DESC"
        query = sqlite_builder.where(date_completed: nil, id: [1, 2])
        query.raw_sql.should match ignore_whitespace sql

        assembler = query.assembler
        assembler.where
        assembler.numbered_parameters.should eq [1, 2]
      end

      it "property defines IN query with booleans" do
        sql = "SELECT #{query_fields} FROM table WHERE \"published\" IN (?,?) ORDER BY id DESC"
        query = sqlite_builder.where(published: [true, false])
        query.raw_sql.should match ignore_whitespace sql

        assembler = query.assembler
        assembler.where
        assembler.numbered_parameters.should eq [true, false]
      end

      it "handles raw SQL" do
        sql = "select #{query_fields} from table where name = 'bob' and age = ? and color = ? order by id desc"
        query = sqlite_builder.where("name = 'bob'").where("age = ?", 23).where("color = ?", "red")
        query.raw_sql.should match ignore_whitespace sql

        assembler = query.assembler
        assembler.where
        assembler.numbered_parameters.should eq [23, "red"]
      end
    end

    context "order" do
      it "uses default sort when no sort is provided" do
        sqlite_builder.raw_sql.should match ignore_whitespace "select #{query_fields} from table order by id desc"
      end

      it "uses specified sort when provided" do
        sql = "select #{query_fields} from table order by id asc"
        sqlite_builder.order(id: :asc).raw_sql.should match ignore_whitespace sql
      end
    end

    context "offset" do
      it "renders the required unbounded limit for an offset-only select" do
        sql = "select #{query_fields} from table order by id desc limit 9223372036854775807 offset 8"
        sqlite_builder.offset(8).raw_sql.should match ignore_whitespace sql
      end

      it "adds offset for first query" do
        sql = "select #{query_fields} from table order by id desc limit 1 offset 3"
        sqlite_builder.offset(3).assembler.first.raw_sql.should match ignore_whitespace sql
      end
    end

    context "limit" do
      it "adds limit for select query" do
        sql = "select #{query_fields} from table order by id desc limit 5"
        sqlite_builder.limit(5).raw_sql.should match ignore_whitespace sql
      end
    end

    context "select projection" do
      it "uses projected columns in SELECT when select(*cols) is called" do
        sql = "select name from table order by id desc"
        sqlite_builder.select(:name).raw_sql.should match ignore_whitespace sql
      end

      it "uses multiple projected columns in SELECT" do
        sql = "select name, age from table order by id desc"
        sqlite_builder.select(:name, :age).raw_sql.should match ignore_whitespace sql
      end

      it "reselect replaces earlier projection in SELECT" do
        sql = "select age from table order by id desc"
        sqlite_builder.select(:name).reselect(:age).raw_sql.should match ignore_whitespace sql
      end

      it "uses all model fields when no projection is set" do
        sql = "select #{query_fields} from table order by id desc"
        sqlite_builder.raw_sql.should match ignore_whitespace sql
      end

      it "projection is preserved through first assembler" do
        sql = "select name from table order by id desc limit 1"
        sqlite_builder.select(:name).assembler.first.raw_sql.should match ignore_whitespace sql
      end
    end
  end
{% end %}
