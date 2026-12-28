{% skip_file unless (env("CURRENT_ADAPTER") || "sqlite") == "sqlite" %}

require "../../../spec_helper"

# JSON built by a subquery and read back through a model's JSON column
# (#447): under `json()` the nested value is an array, not a text that holds
# one. Without `json()` it is text since SQLite 3.55.0 and an array before.
class NestedJsonPost < Grant::Base
  connection sqlite
  table nested_json_posts

  column id : Int64, primary: true
  column doc : JSON::Any?, type: :jsonb
end

describe "a JSON column holding the array of a subquery" do
  before_all do
    NestedJsonPost.migrator.drop_and_create
    NestedJsonPost.adapter.open(&.exec("DROP TABLE IF EXISTS nested_json_tags"))
    NestedJsonPost.adapter.open(&.exec("CREATE TABLE nested_json_tags(post_id INTEGER, tag TEXT)"))
    NestedJsonPost.adapter.open(&.exec("INSERT INTO nested_json_tags VALUES (1, 'a'), (1, 'b')"))
  end

  after_all do
    NestedJsonPost.adapter.open(&.exec("DROP TABLE IF EXISTS nested_json_tags"))
    NestedJsonPost.migrator.drop
  end

  it "reads the array back after an UPDATE, and saves the document unchanged" do
    post = NestedJsonPost.create!(id: 1_i64, doc: JSON.parse(%({"title":"one","text":"[1]"})))
    sql = "UPDATE nested_json_posts SET doc = json_set(doc, '$.tags', " \
          "json((SELECT json_group_array(tag) FROM nested_json_tags WHERE post_id = nested_json_posts.id)))"
    NestedJsonPost.adapter.open(&.exec(sql))
    expected = JSON.parse(%({"title":"one","text":"[1]","tags":["a","b"]}))
    found = NestedJsonPost.find!(post.id)
    found.doc.should eq expected
    found.save!
    NestedJsonPost.find!(post.id).doc.should eq expected
  end
end
