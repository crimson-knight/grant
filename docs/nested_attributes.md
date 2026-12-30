# Nested Attributes for Grant

This feature provides Rails-style nested attributes functionality for Grant (Grant ORM), allowing you to save associated records through the parent record.

## Features

- Type-safe API with explicit type declarations
- Support for creating, updating, and destroying nested records
- Configuration options: `allow_destroy`, `update_only`, `reject_if`, and `limit`
- Validation propagation from nested records to parent
- Compile-time validation for type safety

## Also supported

- `belongs_to` associations: `accepts_nested_attributes_for publisher : Publisher` builds the parent (or updates the current one when its id is given) and saves it before the record.
- `reject_if:` takes `:all_blank`, a proc `->(attrs : Hash(String, Grant::Columns::Type)) { ... }`, or the name of an instance method.
- Submitted ids are checked when the setter runs, with one `WHERE id IN (...)` query, and `Grant::RecordNotFound` is raised for an id that is not part of the association.
- Errors of an invalid nested record land on the owner as `posts.title`, or `posts[0].title` when the association has `index_errors: true`.

## Usage

### Basic Setup

```crystal
class Author < Grant::Base
  connection sqlite
  table authors
  
  column id : Int64, primary: true
  column name : String
  
  has_many :posts
  has_one :profile
  
  # Enable nested attributes with explicit type declaration
  accepts_nested_attributes_for posts : Post, 
    allow_destroy: true,
    reject_if: :all_blank,
    limit: 5
    
  accepts_nested_attributes_for profile : Profile,
    update_only: true
    
  # Enable automatic nested saves via callbacks
  enable_nested_saves
end

class Post < Grant::Base
  connection sqlite
  table posts
  
  column id : Int64, primary: true
  column title : String
  column content : String?
  column author_id : Int64?
  
  belongs_to :author
end

class Profile < Grant::Base
  connection sqlite
  table profiles
  
  column id : Int64, primary: true
  column bio : String?
  column author_id : Int64?
  
  belongs_to :author
end
```

### Creating Records with Nested Attributes

```crystal
author = Author.new(name: "John Doe")
author.posts_attributes = [
  { "title" => "First Post", "content" => "Hello World" },
  { "title" => "Second Post", "content" => "Another post" }
]
author.save # Saves author and creates nested posts
```

### Updating Nested Records

```crystal
author = Author.find(1)
author.posts_attributes = [
  { "id" => 1, "title" => "Updated Title" },  # Updates existing post
  { "title" => "New Post" }                   # Creates new post
]
author.save
```

For `has_many` and `has_one` associations, a submitted `id` must identify a
record in that parent's association. IDs from another parent are rejected and
added to the parent's errors; they are never updated or destroyed.

### Destroying Nested Records

When `allow_destroy: true` is set:

```crystal
author = Author.find(1)
author.posts_attributes = [
  { "id" => 1, "_destroy" => "true" }  # Marks post for destruction
]
author.save # Deletes the post
```

## Configuration Options

### allow_destroy

Enables destruction of nested records via the `_destroy` flag:

```crystal
accepts_nested_attributes_for posts : Post, allow_destroy: true
```

### update_only

Only allows updates to existing records, prevents creation:

```crystal
accepts_nested_attributes_for profile : Profile, update_only: true
```

When `update_only: true` is used for a singular association, the nested
attributes update the existing associated record even when the `id` is omitted.
If no associated record exists, the parent receives an association error rather
than silently dropping the submitted attributes.

`update_only` looks at the owner at the moment of the save. A new owner gets the
child; a stored owner without a child gets the error. An owner whose first save
was rolled back is new again, so its next save creates the child.

### reject_if

Rejects nested attributes based on conditions:

```crystal
accepts_nested_attributes_for posts : Post, reject_if: :all_blank
```

Currently supports `:all_blank` which rejects attributes where all values are blank.

### limit

Limits the number of nested records:

```crystal
accepts_nested_attributes_for variants : Variant, limit: 3
```

## Important Notes

### Type Declaration Required

The macro requires explicit type declaration for compile-time safety:

```crystal
# Correct
accepts_nested_attributes_for posts : Post

# Incorrect - will raise compile error
accepts_nested_attributes_for :posts
```

### Enable Nested Saves

After declaring all nested attributes, call `enable_nested_saves` to set up the after_save callback:

```crystal
class Author < Grant::Base
  # ... associations ...
  
  accepts_nested_attributes_for posts : Post
  accepts_nested_attributes_for profile : Profile
  
  # Must be called after all accepts_nested_attributes_for declarations
  enable_nested_saves
end
```

### Manual Integration

For manual saves, declare the associations and call their generated save methods after the owner saves. Each method checks for pending work. This example uses SQLite.

```crystal
class Post < Grant::Base
  connection sqlite
  table guide_posts
  column id : Int64, primary: true
  column author_id : Int64?
  column title : String
end

class Profile < Grant::Base
  connection sqlite
  table guide_profiles
  column id : Int64, primary: true
  column author_id : Int64?
  column bio : String
end

class Author < Grant::Base
  connection sqlite
  table guide_authors
  column id : Int64, primary: true
  column name : String?
  has_many :posts, class_name: Post, foreign_key: :author_id
  has_one :profile, class_name: Profile, foreign_key: :author_id
  accepts_nested_attributes_for posts : Post
  accepts_nested_attributes_for profile : Profile

  # Saves both associations after writing this author.
  def save(**args) : Bool
    return false unless super(**args)
    posts_saved = save_nested_posts
    save_nested_profile && posts_saved
  end
end
```

## How It Works

1. The `accepts_nested_attributes_for` macro generates:
   - An attributes setter method (e.g., `posts_attributes=`)
   - A private save method (e.g., `save_nested_posts`)
   - Configuration for the nested attributes behavior

2. Each accepted entry keeps its submitted fields, original position and whether it has been stored. For an unloaded association, assignment checks all submitted child IDs in one query. Validation and the nested write each look up all remaining IDs in one query. A loaded association supplies its own members without another membership query. Validation uses a private record, so a later autosave cannot write a discarded update. When updating by ID, a loaded collection member contributes its unsaved edits. A singular child starts from its stored fields. The association's own autosave can still save edits you made directly. Call `reload_association` or `reset_association` after changing membership elsewhere. A child that has moved or disappeared stays pending with an association error.

3. When `enable_nested_saves` is called, it sets up an `after_save` callback. A `belongs_to` parent does not wait for it: the parent is saved before the record, with or without `enable_nested_saves`. With `autosave: false` on the association, only a parent that took nested attributes is saved. Any other parent is treated as if there were no `accepts_nested_attributes_for`.

   Attributes for a `belongs_to` parent that the record does not have are reported as an error on the record by every save (with `enable_nested_saves`). That ends when the record gets another parent (through `publisher=` or a new value of the foreign key), when attributes are submitted again, and with `reload`. Reading the parent again with `reload_publisher` or `reset_publisher` leaves that error in place. `reload` also discards the attributes submitted for the parent, and so do `lock!`, `reload_with_lock` and `with_lock`.

4. After the parent record saves successfully, the callback processes all nested attributes:
   - Creates new records (unless `update_only: true`)
   - Updates existing records by ID
   - Destroys records marked with `_destroy` (if `allow_destroy: true`)

5. Validation errors from nested records are propagated to the parent

6. A retry skips entries already stored. If the first post succeeds and the next two fail, `posts_nested_attributes` and `nested_attributes_data["posts"]` return copies of just those two attribute hashes in order. Their errors still use positions 1 and 2. Once all posts succeed, the first reader returns `nil` and the second hash omits `"posts"`. The submission copies mutable values, including arrays and byte buffers, on input and again for each reader and child. Editing any of these copies leaves the pending work unchanged. Use `posts_attributes=` to replace the pending posts. Include the IDs of stored posts you intend to update.

7. A new child receives the saved owner's key before validation. If a transaction rolls back while a submission is still pending, its entries written in that transaction become eligible again. For example, if an article succeeds and its cover fails, a commit leaves just the cover pending. A rollback or savepoint rollback makes both pending. The owner releases the submission when every association succeeds, and a rollback of that save brings it back. A replacement submission keeps its own progress. See [Who a submitted record belongs to](#who-a-submitted-record-belongs-to).

8. An empty list cancels pending child entries for a `has_many` or `has_one` association. If an ID check raises `Grant::RecordNotFound`, the previous child submission stays pending. A child callback that refuses an update adds its error to the owner. Check the owner's errors after saving, then correct the problem and save again.

9. For a `belongs_to` parent, `[]` raises `ArgumentError` if the record still holds the submitted parent and that parent is new, changed or marked for destruction. The submission stays intact. Saving after rescuing the error still writes the edit or destroys the parent. Assign the intended parent, or call `reload` on a stored owner to discard local edits and read it again. An empty list can clear a missing-parent error. It leaves a stored, unchanged parent or a caller's replacement in place.

10. A `belongs_to` submission accepts at most one parent hash after filtering, and a second accepted hash raises `ArgumentError` before either changes the current submission (`Maximum 1 record is allowed. Got 2 records instead.`).

### Two edits to the same parent

Edits to the same parent add up until you save. For example, suppose a stored
`book` belongs to `publisher` and accepts nested attributes for that association.
The second submission changes only the city. The first edit to the name still
takes effect.

```crystal
book.publisher_attributes = {id: publisher.id, name: "Typo"}
book.publisher_attributes = {id: publisher.id, city: "X"}
book.save!
publisher.reload
# publisher.name == "Typo" and publisher.city == "X"
```

### Who a submitted record belongs to

Whatever a form submitted is stored exactly once, under the record it was
submitted to, or the save says why not. A link that was not submitted anew stays
as it was.

- **`reset_`**: `reset_pub` drops the submitted publisher and gives the book back
  the link it had before the submission. A link the caller set after the
  submission stays as the caller set it. A book without a publisher still has
  none. `reload_pub`, `reset_association(:pub)`, `reload_association(:pub)` and
  `clear_loaded_associations` do the same. Once the book is saved, the submitted
  publisher is its link, and a reset keeps it. For `has_many` and `has_one`,
  `reset_notes` only forgets the loaded notes; submit `[]` to take back the
  submitted ones.
- **A rollback**: after a rollback, the next save stores the newest submitted
  edit, once. It holds for an edit that was only submitted, for one that was
  saved before the rollback, and for a savepoint. It also holds for submitted
  children: a list that was stored and rolled back waits for the next save again,
  unless you submitted another list, or `[]`, since.
- **`dup` and `clone`**: a submission belongs to the record it was given to.
  `dup` and `clone` start with an empty list of submitted records; the original
  keeps its own. Saving, replacing or emptying one list leaves the other as it
  was. The copy of a book with a submitted publisher has the link of before the
  submission.

```crystal
book.pub_attributes = {name: "Other"}
copy = book.dup
book.reset_pub
book.save! # the book still has its first publisher, and so does the copy

Book.transaction do
  book.pub_attributes = {name: "First"}
  book.save!
  book.pub_attributes = {id: book.pub_id, name: "Second"}
  raise Grant::Transaction::Rollback.new
end
book.save! # stores one new publisher, "Second"
```

### Foreign keys of several columns

`accepts_nested_attributes_for` works on a `has_many`, `has_one` and `belongs_to`
whose foreign key has two or more columns, with every option:

```crystal
class Order < Grant::Base
  column shop_id : Int64, primary: true, auto: false
  column order_no : Int64, primary: true, auto: false
  include Grant::CompositePrimaryKey
  composite_primary_key shop_id, order_no

  has_many :lines, class_name: Line, foreign_key: {:shop_id, :order_no}
  accepts_nested_attributes_for lines : Line
  enable_nested_saves
end

order = Order.new(shop_id: 1_i64, order_no: 7_i64)
order.lines_attributes = [{sku: "A-1"}]
order.save! # the line has shop_id 1 and order_no 7
```

- Every column of the foreign key is stored. A record belongs to the owner only
  when all of its key columns match; the id of a record that shares some of them
  raises `Grant::RecordNotFound`.
- Declare the foreign key columns before `accepts_nested_attributes_for`.
- A record whose own primary key has several columns is named by all of them,
  joined by `-` as in `to_param`: `{id: "1-7", _destroy: true}`. Grant reads the
  owner's records to find it. A text that fits two of them names neither.
- `id` always names a stored record. A new record whose key has a column named
  `id` gets that column from your code, not from the submitted attributes.
- A new record waits while a column that its foreign key references is empty, and
  the owner's errors say so.
- A `belongs_to` with several key columns saves the parent that took submitted
  attributes. It still does not save a parent that you assigned.

## Limitations

- Associations must be defined before calling `accepts_nested_attributes_for`
- The `enable_nested_saves` macro must be called after all `accepts_nested_attributes_for` declarations
- Currently only supports `:all_blank` for the `reject_if` option
- Nested attributes for polymorphic associations are not yet supported
