<a href="#install">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/brand/hero-dark.svg">
  <img src="docs/brand/hero-light.svg" width="100%" alt="Install Grant: jump to the Install section below. The artwork reads Grant: your models, your database. Grant, the Amber crew's records keeper, holds a file in a records warehouse. Beside him a panel types a User model that extends Grant::Base and lists its email column, an email validation and an orders association.">
</picture>
</a>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/badges-dark.svg">
    <img src="docs/brand/badges-light.svg" alt="Crystal 1.19 or newer, below 2.0. PostgreSQL, MySQL, SQLite. Its own SQLite engine. MIT license.">
  </picture>
</p>

<p align="center">
  <b>Grant is the Active Record ORM for Crystal.</b><br>
  Define typed model columns and associations, then build queries with Crystal methods. Some checks, including unknown field names, happen at runtime. It is the ORM that <a href="https://github.com/amberframework/amber">Amber V2</a> apps use, and it works in any Crystal program.
</p>

## Install

Follow the [installation guide](docs/getting-started/installation.md) for the pinned Grant dependency and database setup. Install with [Minecart](https://github.com/crimson-knight/shards) and commit the resulting `shard.lock`.

The [SQLite quick start](docs/quick_start.md) walks through creating a model, saving it, and reading records back. For a complete application, [build a blog](docs/getting-started/quick-start.md).

## How a query travels

```mermaid
flowchart LR
  A["Post.where(published: false)"] --> B["Query::Builder<br/>builds the query"]
  B -->|".to_a"| C["adapter<br/>PostgreSQL, MySQL, SQLite"]
  C --> D[("your database")]
  D --> E["typed Post records<br/>(Enumerable)"]
  classDef amber fill:#FFF0D7,stroke:#A93D08,color:#211914
  classDef store fill:#A93D08,stroke:#A93D08,color:#FFF9EF
  class A,B,C,E amber
  class D store
```

## ActiveRecord compatibility

See the [generated ActiveRecord 8 parity tracker](docs/PARITY.md) for the
current score, per-feature evidence, known gaps, and prioritized missing
features.

**Grant's Unique Features:**
- **Horizontal Sharding**: Built-in support for distributing data across multiple databases
- **Enumerable Query Builder**: `Query::Builder` includes `Enumerable(Model)` — use `map`, `select`, `reduce`, and all standard collection methods directly on query chains without `.all`
- **Crystal Type Safety**: Compile-time type checking eliminates many runtime errors
- **Fiber-based Concurrency**: Native async support without callback complexity

## Requirements

Crystal 1.19.0 or newer (below 2.0). `shard.yml` declares the minimum, and CI
proves it on every pull request; see [docs/RELEASING.md](docs/RELEASING.md).

## Regex support is opt-in

Grant's default path (model definition, columns, attributes, associations,
querying, saving, validating, logging, and the SQLite and PostgreSQL adapters)
uses hand-written text checks, so an app built on it links no PCRE2. Features
whose purpose is a regular expression load only when you ask for them:

```crystal
require "grant"
require "grant/adapter/sqlite"
require "grant/regex" # after grant, before the models that use it
```

`require "grant/regex"` turns on:

- `validates_format_of` (and `validates :field, format: /.../`)
- Regex entries in `filter_attributes` and `Grant.settings.filter_attributes`
- the `REGEXP` SQL operator on SQLite connections
- `Grant::Validators::BuiltIn::CommonFormats::EMAIL_REGEX` and `URL_REGEX`

Without it, `validates_format_of` and a Regex `filter_attributes` stop at
compile time with a message naming the require, and SQLite reports
`no such function: REGEXP`. `validates_email` and `validates_url` need no
opt-in. `scripts/check_pcre2_linkage.rb` builds probe apps and checks that
their binaries link no PCRE2.

## BigDecimal support is opt-in

Grant's default path requires Crystal's `big` nowhere, so an app without
decimal columns links no GMP. BigDecimal support loads only when you ask for
it, before `grant`:

```crystal
require "grant/big_decimal" # before grant
require "grant"
require "grant/adapter/sqlite"
```

`require "grant/big_decimal"` turns on:

- `column price : BigDecimal` (with `precision:` and `scale:`)
- `BigDecimal` values in queries, mass assignment and dirty tracking
  (`Grant::Columns::Type`), and as column defaults in schema statements
- exact `BigDecimal` sums: `sum(:price)` on a decimal column or expression,
  and `sum(:price, as: BigDecimal)`

The column value types are fixed as Grant loads, which is why the require
comes first; `Grant::BIG_DECIMAL_SUPPORT` tells which way an app was built. An
app that already requires `big` before `grant` has the support without this
file. Without it, a `BigDecimal` column and `sum(as: BigDecimal)` stop at
compile time with a message naming the require, and the sum of an expression
or joined column is an `Int64` when it is a whole number in range and a
`Float64` otherwise. `scripts/check_gmp_linkage.rb` builds probe apps and
checks that their binaries link no GMP.

## No libz with `-Dwithout_zlib`

Grant compresses encrypted attributes (`compress: true`) and computes CRC-32
with the deflate component of the [Mica](https://github.com/amberframework/mica)
shard, written in Crystal, so it calls no libz. An app built with
`crystal build -Dwithout_zlib` links no libz;
`scripts/check_zlib_linkage.rb` builds probe apps that way and checks their
binaries.

## SQLite on Grant's own engine (no libsqlite3)

> [!WARNING]
> **Grant's own SQLite engine has two confirmed bugs that can lose or damage data.**
> Releases v0.31.0, v0.32.0 and v0.32.1 are confirmed affected; other releases
> that include the engine may be.
>
> - A `DELETE` that fails inside a transaction can still lose the row on `COMMIT` ([#351](https://github.com/crimson-knight/grant/issues/351)).
> - `INSERT OR REPLACE` with a delete trigger or cascade can store duplicates in a `UNIQUE` column, or in the primary key of a `WITHOUT ROWID` table, and damage the index ([#352](https://github.com/crimson-knight/grant/issues/352)).
>
> **Who has it:** apps that require `grant/adapter/sqlite/grant_engine`. New SQLite
> apps made with amber_cli 2.0.19 to 2.0.28 do by default. The `amber database`
> commands of those versions also run on the engine, even for an app that uses
> the C library.
>
> **What to change:** use the C SQLite library. In an Amber app the line is in
> `config/database.cr`:
>
> ```crystal
> require "grant/adapter/sqlite" # was: require "grant/adapter/sqlite/grant_engine"
> ```
>
> No shard is needed, but the C SQLite library (libsqlite3) must be installed
> where the app is built and where it runs. Also remove
> `Grant.settings.sqlite_engine = :grant` and the build flag
> `-Dgrant_without_libsqlite3` if the app uses them. This changes the app only,
> not the `amber database` commands.
>
> **Check your database:** stop the app and copy the database file. The copy must
> include any `-wal` and `-journal` files beside it. Run both checks on the copy
> with the standard `sqlite3` program:
>
> - `PRAGMA integrity_check;` prints `ok` when healthy. For #352 it prints `non-unique entry in index ...`, `wrong # of entries in index ...` or `row not in PRIMARY KEY order for ...`.
> - `PRAGMA foreign_key_check;` prints nothing when healthy. It finds the orphaned child row left by #351.
>
> A clean result does not prove that no row was lost. A fixed release is being
> prepared.

Grant includes a SQLite engine written in Crystal (`Grant::SQLiteEngine`). It
reads and writes ordinary SQLite database files (rollback journal and WAL,
with the C library's file format and locks), so a database it writes opens in
the `sqlite3` tool, and a database the C library wrote opens in Grant. A
database it writes can fail `PRAGMA integrity_check` because of
[#352](https://github.com/crimson-knight/grant/issues/352).

It runs the SQL Grant, micrate and the Amber CLI emit, and aims to match SQLite
3.51.0's results, messages and result codes. #351, #352 and
[#353](https://github.com/crimson-knight/grant/issues/353) are known differences.
A construct it leaves out (window functions, RIGHT and FULL joins, `CREATE TABLE ... AS SELECT`, virtual tables) raises
`Grant::SQLiteEngine::UnsupportedSQL` naming it. `load_extension()` fails with the
SQL error `not authorized`.

It runs triggers: `BEFORE` and `AFTER` triggers on tables, and `INSTEAD OF`
triggers on views. One case is known to be wrong: when `DROP TABLE` deletes child rows through
`ON DELETE CASCADE`, the child table's triggers do not fire, so a trigger that
should refuse the `DROP` is ignored (#353).

To run an app on the engine and link no C SQLite library, require the adapter
this way:

```crystal
require "grant"
require "grant/adapter/sqlite/grant_engine"
```

`Grant.settings.sqlite_engine` then starts at `:grant`. `require
"grant/adapter/sqlite"` alone compiles only the C library, and setting
`:grant` there raises an `ArgumentError` naming the require. An app that
requires both keeps both engines with the C library as the default; there
`Grant.settings.sqlite_engine = :grant` (in `config/initializers/grant.cr`)
moves it onto the engine while keeping the C library one setting away. `scripts/check_sqlite3_linkage.rb` builds
probe apps both ways and checks their binaries.

## Comprehensive Feature Examples

Here are 3 example models that demonstrate every feature available in Grant:

### Example 1: User Model (Security & Core Features)

```crystal
class User < Grant::Base
  connection pg
  table users
  
  # Primary key and basic columns
  column id : Int64, primary: true
  column email : String
  column first_name : String
  column last_name : String
  column age : Int32?
  column bio : String?
  column active : Bool = true
  column login_count : Int32 = 0
  column last_login_at : Time?
  
  # Security features
  encrypts :ssn, :credit_card_number
  encrypts :phone_number, deterministic: true  # For searchable encryption
  has_secure_token :auth_token
  has_secure_token :api_key, length: 32, alphabet: :hex
  
  # Signed IDs for secure URLs
  include Grant::SignedId
  
  # Token generation for password resets
  include Grant::TokenFor
  generates_token_for :password_reset, expires_in: 15.minutes do
    password_salt
  end
  
  # Data normalization
  normalizes :email, &.downcase.strip
  normalizes :first_name, &.strip.titleize
  
  # Enum attributes
  enum Role
    Guest
    Member
    Admin
    SuperAdmin
  end
  enum_attribute role : Role = :member
  
  enum Status
    Active = 0
    Suspended = 1
    Banned = 2
  end
  enum_attribute status : Status = :active, column_type: Int32
  
  # Validations with contexts
  validates_presence_of :email, :first_name, :last_name
  validates_uniqueness_of :email
  validates_email :email
  validates_length_of :first_name, minimum: 2, maximum: 50
  validates_numericality_of :age, greater_than: 0, less_than: 150, allow_nil: true
  validates_inclusion_of :role, in: Role.values, on: :admin_update
  
  # Custom validations
  validate :email, "must be corporate email", on: :corporate do |user|
    user.email.ends_with?("@company.com")
  end
  
  validate "cannot be admin if under 18" do |user|
    !(user.admin? && user.age.try(&.< 18))
  end
  
  # Callbacks
  before_save :update_login_count
  after_create :send_welcome_email
  after_commit :notify_admin, on: :create
  before_destroy :cleanup_sessions
  
  # Associations
  has_many :orders, dependent: :destroy
  has_many :addresses, as: :addressable
  has_one :profile, dependent: :destroy
  has_many :comments, dependent: :nullify
  
  # Scopes
  scope :active, ->{ where(active: true) }
  scope :admins, ->{ admin }
  scope :recent, ->{ where.gteq(:created_at, 7.days.ago) }
  default_scope ->{ where(active: true) }
  
  # Timestamps
  timestamps
  
  private def update_login_count
    if last_login_at_changed?
      self.login_count += 1
    end
  end
  
  private def send_welcome_email
    # Email logic here
  end
  
  private def notify_admin
    # Admin notification logic
  end
  
  private def cleanup_sessions
    # Session cleanup logic
  end
end
```

### Example 2: Order Model (Associations & Business Logic)

```crystal
class Order < Grant::Base
  connection pg
  table orders
  
  # Columns with various types
  column id : Int64, primary: true
  column order_number : String
  column total_amount : Float64
  column tax_amount : Float64 = 0.0
  column discount_amount : Float64 = 0.0
  column notes : String?
  column metadata : JSON::Any?
  column shipped_at : Time?
  column lock_version : Int32 = 0  # For optimistic locking
  
  # Associations
  belongs_to :user
  belongs_to :shipping_address, class_name: "Address", optional: true
  belongs_to :billing_address, class_name: "Address", optional: true
  has_many :line_items, dependent: :destroy
  has_many :products, through: :line_items
  has_many :order_events, dependent: :destroy
  has_one :payment, dependent: :destroy
  
  # Nested attributes
  accepts_nested_attributes_for line_items : LineItem,
    allow_destroy: true,
    reject_if: ->(attrs : Hash) { attrs["quantity"]?.try(&.to_i) == 0 },
    limit: 50
  
  accepts_nested_attributes_for payment : Payment,
    update_only: true
  
  # Polymorphic associations
  has_many :activities, as: :trackable
  
  # Enum for order status
  enum Status
    Pending
    Processing
    Shipped
    Delivered
    Cancelled
    Refunded
  end
  enum_attribute status : Status = :pending
  
  enum Priority
    Low = 1
    Medium = 2
    High = 3
    Urgent = 4
  end
  enum_attribute priority : Priority = :medium, column_type: Int32
  
  # Serialized columns
  serializes :shipping_options, Array(String)
  serializes :custom_fields, Hash(String, String)
  
  # Value objects / Aggregations
  aggregation :shipping_info,
    class_name: ShippingInfo,
    mapping: {
      shipping_method: :method,
      shipping_cost: :cost,
      estimated_delivery: :delivery_date
    }
  
  # Validations
  validates_presence_of :order_number, :total_amount
  validates_uniqueness_of :order_number
  validates_numericality_of :total_amount, greater_than: 0
  validates_numericality_of :tax_amount, greater_than_or_equal_to: 0
  validates_length_of :notes, maximum: 1000, allow_blank: true
  
  # Advanced validations
  validate "total must equal sum of line items" do |order|
    calculated_total = order.line_items.sum(&.total_price)
    (order.total_amount - calculated_total).abs < 0.01
  end
  
  # Optimistic locking
  include Grant::Locking::Optimistic
  
  # Callbacks for business logic
  before_create :generate_order_number
  before_save :calculate_totals
  after_update :track_status_changes
  
  # Transaction callbacks
  after_commit :send_confirmation_email, on: :create
  after_commit :notify_fulfillment, if: ->(order : Order) { order.processing? }
  
  # Scopes
  scope :recent, ->{ where.gteq(:created_at, 30.days.ago) }
  scope :high_value, ->{ where.gt(:total_amount, 500.0) }
  scope :needs_shipping, ->{ where(status: [Status::Processing, Status::Shipped]) }
  
  # Class methods with locking
  def self.process_pending_orders
    transaction do
      pending.each do |order|
        order.with_lock do |locked_order|
          locked_order.processing!
          locked_order.save!
        end
      end
    end
  end
  
  # Instance methods
  def can_be_cancelled?
    pending? || processing?
  end
  
  def total_with_tax
    total_amount + tax_amount
  end
  
  timestamps
  
  private def generate_order_number
    self.order_number = "ORD-#{Time.utc.to_unix}-#{SecureRandom.hex(4)}"
  end
  
  private def calculate_totals
    if line_items.any?
      self.total_amount = line_items.sum(&.total_price)
      self.tax_amount = total_amount * 0.08  # 8% tax
    end
  end
  
  private def track_status_changes
    if status_changed?
      order_events.create!(
        event_type: "status_change",
        from_status: status_was,
        to_status: status,
        occurred_at: Time.utc
      )
    end
  end
end

# Supporting value object
struct ShippingInfo
  getter method : String
  getter cost : Float64
  getter delivery_date : Time?
  
  def initialize(@method : String, @cost : Float64, @delivery_date : Time? = nil)
  end
  
  def express?
    method.includes?("Express") || method.includes?("Overnight")
  end
end
```

### Example 3: Product Model (Advanced Features & Sharding)

```crystal
require "grant/regex" # for validates_format_of below

class Product < Grant::Base
  # Sharding configuration
  connection :products_shard
  table products
  
  # Sharding key for horizontal distribution
  shard_key :category_id
  
  # Advanced column types
  column id : Int64, primary: true
  column sku : String
  column name : String
  column description : String?
  column price : Float64
  column cost : Float64?
  column weight : Float32?
  column dimensions : Array(Float32)?  # [length, width, height]
  column tags : Array(String)?
  column features : JSON::Any?
  column search_vector : String?  # For full-text search
  column image_data : Bytes?  # Binary data
  
  # Custom attribute with converter
  column metadata : JSON::Any, converter: Grant::Converters::Json
  
  # UUID as alternative key
  column uuid : UUID, auto: false
  
  # Polymorphic associations
  has_many :comments, as: :commentable
  has_many :attachments, as: :attachable
  has_many :taggings, as: :taggable
  has_many :tags, through: :taggings
  
  # Regular associations
  belongs_to :category
  belongs_to :brand, optional: true
  has_many :line_items
  has_many :orders, through: :line_items
  has_many :reviews, dependent: :destroy
  has_many :variants, class_name: "ProductVariant", dependent: :destroy
  
  # Self-referential association
  belongs_to :parent_product, class_name: "Product", optional: true
  has_many :child_products, class_name: "Product", foreign_key: :parent_product_id
  
  # Advanced enum with custom storage
  enum Availability
    InStock = "in_stock"
    OutOfStock = "out_of_stock"
    Discontinued = "discontinued" 
    PreOrder = "pre_order"
  end
  enum_attribute availability : Availability = :in_stock
  
  # Multiple enums
  enum_attributes visibility: {type: Visibility, default: :public},
                  condition: {type: Condition, default: :new}
  
  enum Visibility
    Public
    Private
    Hidden
  end
  
  enum Condition
    New
    Used
    Refurbished
  end
  
  # Serialized attributes for complex data
  serializes :specifications, Hash(String, JSON::Any)
  serializes :variants_data, Array(NamedTuple(name: String, price: Float64))
  serializes :shipping_info, ShippingDetails
  
  # Virtual attributes via Attribute API
  attribute :display_name : String do
    "#{brand.try(&.name)} #{name}".strip
  end
  
  attribute :profit_margin : Float64 do
    return 0.0 unless cost && price
    ((price - cost) / price) * 100
  end
  
  # Advanced validations
  validates_presence_of :sku, :name, :price
  validates_uniqueness_of :sku, scope: :category_id
  validates_numericality_of :price, greater_than: 0
  validates_numericality_of :cost, greater_than: 0, allow_nil: true
  validates_format_of :sku, with: /\A[A-Z]{2}-\d{4}-[A-Z]{2}\z/
  validates_length_of :name, minimum: 3, maximum: 200
  validates_length_of :description, maximum: 5000, allow_blank: true
  
  # Conditional validations
  validates_presence_of :cost, if: :track_inventory?
  validates_numericality_of :weight, greater_than: 0, if: :requires_shipping?
  
  # Custom validators
  validate "price must be higher than cost" do |product|
    return true unless product.cost && product.price
    product.price > product.cost
  end
  
  validate :valid_dimensions
  validate :valid_features_json
  
  # Callbacks with conditions
  before_validation :normalize_sku, :generate_uuid
  before_save :calculate_search_vector, if: :name_changed?
  after_save :update_search_index, if: :saved_changes?
  after_create :notify_inventory_system
  after_update :sync_with_external_api, if: :price_changed?
  before_destroy :check_for_pending_orders
  
  # Advanced scoping
  scope :available, ->{ where.not(availability: Availability::Discontinued) }
  scope :in_stock, ->{ in_stock }  # Uses enum scope
  scope :by_category, ->(cat : Category) { where(category: cat) }
  scope :price_range, ->(min : Float64, max : Float64) { 
    where.gteq(:price, min).lteq(:price, max) 
  }
  scope :featured, ->{ where(featured: true) }
  scope :with_reviews, ->{ 
    joins(:reviews).group("products.id").having("COUNT(reviews.id) > 0") 
  }
  
  # Complex scopes with OR conditions
  scope :search, ->(term : String) {
    where.like(:name, "%#{term}%")
         .or { |q| q.where.like(:description, "%#{term}%") }
         .or { |q| q.where.like(:sku, "%#{term}%") }
  }
  
  # Aggregation methods
  def self.average_price_by_category
    group(:category_id).calculate(:average, :price)
  end
  
  def self.inventory_report
    select("category_id, COUNT(*) as total, 
            SUM(CASE WHEN availability = 'in_stock' THEN 1 ELSE 0 END) as in_stock")
      .group(:category_id)
  end
  
  # Instance methods with business logic
  def in_stock?
    availability == Availability::InStock
  end
  
  def can_be_ordered?
    in_stock? || availability == Availability::PreOrder
  end
  
  def discounted_price(discount_percent : Float64)
    price * (1 - discount_percent / 100)
  end
  
  # Dirty tracking examples
  def price_increased?
    price_changed? && price > price_was
  end
  
  def significant_change?
    price_changed? && (price - price_was).abs > 10.0
  end
  
  # Locking for concurrent access
  def update_price_with_lock(new_price : Float64)
    with_lock do |locked_product|
      locked_product.price = new_price
      locked_product.save!
    end
  end
  
  # Connection management for read replicas
  def self.search_readonly(term : String)
    using_connection(:read_replica) do
      search(term).limit(100)
    end
  end
  
  timestamps
  
  private def track_inventory?
    !digital_product?
  end
  
  private def requires_shipping?
    !digital_product? && weight.nil?
  end
  
  private def digital_product?
    category.try(&.name) == "Digital"
  end
  
  private def normalize_sku
    self.sku = sku.upcase.strip if sku
  end
  
  private def generate_uuid
    self.uuid = UUID.random if uuid.nil?
  end
  
  private def calculate_search_vector
    # Build search vector for full-text search
    self.search_vector = [name, description, tags.try(&.join(" "))].compact.join(" ")
  end
  
  private def valid_dimensions
    return unless dimensions
    if dimensions.size != 3 || dimensions.any?(&.<= 0)
      errors.add(:dimensions, "must be 3 positive numbers")
    end
  end
  
  private def valid_features_json
    return unless features
    # Validate JSON structure
    unless features.as_h?
      errors.add(:features, "must be a valid JSON object")
    end
  end
end

# Supporting serialized object
struct ShippingDetails
  getter weight_class : String
  getter fragile : Bool
  getter special_handling : Array(String)
  
  def initialize(@weight_class : String, @fragile : Bool = false, @special_handling : Array(String) = [] of String)
  end
  
  def requires_special_care?
    fragile || special_handling.any?
  end
end
```

These examples demonstrate **every Grant feature** including:

- **Core ORM**: Columns, types, primary keys, timestamps
- **Associations**: belongs_to, has_many, has_one, through, polymorphic, self-referential
- **Validations**: All built-in validators, custom validations, conditional validation, contexts
- **Callbacks**: All lifecycle and transaction callbacks
- **Security**: Encryption, secure tokens, signed IDs, token generation, normalization
- **Advanced Features**: Enums, serialization, value objects, dirty tracking, attribute API
- **Database Features**: Transactions, locking (optimistic/pessimistic), sharding, multiple connections
- **Query Features**: Scopes, complex queries with OR/NOT, aggregations
- **Performance**: Connection management, read replicas, eager loading

Each model showcases different aspects while remaining realistic examples of how Grant would be used in production applications.

## Documentation

[Documentation](docs/readme.md)

[PostgreSQL Schema Tenancy](docs/schema_tenancy.md)

### Experimental Features

- **[Horizontal Sharding](docs/SHARDING.md)** ⚠️ - Distribute data across multiple databases (Alpha - not production ready)

## Contributing

Grant follows [Amber's contributor process](CONTRIBUTING.md). Discuss your plan on the issue and link it from your pull request. Every change must be [amber-lsp lint clean](CONTRIBUTING.md#lint). [Questions and help](.github/SUPPORT.md) go to Discord or Discussions, and [security problems](.github/SECURITY.md) go to private reporting.

## Running the specs

Use the project `crystal-alpha` toolchain. When `CURRENT_ADAPTER` is unset, the spec helper defaults to SQLite at `./grant_green.db`. Keep compilation in a private cache for parallel runs:

```sh
CRYSTAL_CACHE_DIR=$PWD/.crystal-cache crystal-alpha spec
```

Grant's SQLite engine specs compare the engine with C SQLite 3.51.0, the
reference build from `sqlite-amalgamation-3510000.zip` (pinned by sha256 in
the script). Link that build ahead of the system's library:

```sh
export CRYSTAL_LIBRARY_PATH=$(scripts/build_reference_sqlite.sh /tmp/sqlite-3510000)
crystal-alpha spec spec/grant/sqlite_engine/query/select_spec.cr
```

Against any other libsqlite3, such as the one macOS ships, the comparisons
whose answers depend on the SQLite release or its build options are
pending, and each pending line names the library that is linked.

Run against the Dockerized PostgreSQL service with:

```sh
docker compose -f docker-compose.test.yml up -d --wait postgres-primary
CRYSTAL_CACHE_DIR=$PWD/.crystal-cache CURRENT_ADAPTER=pg PG_DATABASE_URL=postgres://grant:test_password@localhost:5434/grant_test crystal-alpha spec
```

Run against Dockerized MySQL 8 with:

```sh
docker compose -f docker-compose.test.yml up -d --wait mysql8
CRYSTAL_CACHE_DIR=$PWD/.crystal-cache CURRENT_ADAPTER=mysql MYSQL_DATABASE_URL=mysql://grant:test_password@127.0.0.1:3308/grant_test crystal-alpha spec
```

`make mysql-spec` starts MySQL 8 and runs the same full suite.

Line coverage of `src/` is measured with kcov on Linux in CI (`scripts/coverage.sh`), running the suite on the SQLite adapter in the groups `scripts/coverage-groups.sh` prints. `.coverage-floor` holds the floor: a pull request that drops coverage below it fails, and one that raises coverage may raise the floor.

### On PostgreSQL and MySQL servers that other work shares

`scripts/shared_server_specs.rb` runs the specs against servers that are already running and used by other work too (the Mac Studio's, for one). Each run gets its own login and database, named `grant_spec_<job>_<start time>_<random>` (32 characters, MySQL's user name limit): `<job>` is the first 6 hex digits of the SHA-256 of the cluster-pool job id, whose full text is stored as the comment on the run's login (and, on PostgreSQL, its database; MySQL has no database comments); the start time is in seconds, base 36; and 6 random base-36 characters keep two runs started in the same second apart. The harness supplies that name with a trailing underscore as `GRANT_SPEC_DATABASE_PREFIX`. When the run ends, passed, failed, or stopped by INT, TERM or HUP, the script drops the run's databases and login. The spec command runs in the script's own process group, so cluster-pool's TERM and KILL reach it; a command still running 15 s after a stop signal is killed, so the drop finishes before the pool's KILL. A run stopped by KILL is dropped by the next run's sweep of runs older than `GRANT_SHARED_DB_MAX_AGE` (default 12h), or at once with `scripts/shared_server_specs.rb cleanup <name>`. Cleanup and sweep identify a run by its exact login.

- PostgreSQL drops every database owned by the run role, including databases outside the prefix. It then runs `DROP OWNED BY` in the admin database and drops the role.
- MySQL checks schema-level `CREATE` grants for the exact run account at host `%`. It matches explicit schema names and the harness's escaped prefix grant. Each new account stores hashes of the schema names visible before the run. Cleanup excludes those schemas, even after a later grant. Older accounts without this snapshot are limited to their original name and prefix. Keep the run's grants exclusive to the run. MySQL does not record the creator in its grant catalog, so another session creating a schema under those grants during the run could put it in scope.

Both adapters check every candidate before issuing any drops. Database names must use 1–63 lowercase ASCII letters, digits or underscores. Cleanup quotes each identifier and stops for review if any candidate fails the check.

If MySQL cannot verify schema grants, the harness reports the affected account and leaves its login and databases in place. Restore the admin's access to `mysql.*`, then retry `scripts/shared_server_specs.rb cleanup <name> --adapter mysql`. A failed drop returns status 3 from `cleanup` or `sweep`. If the initial sweep fails, `run` returns 3 before starting the command. Repeating a completed cleanup reports `nothing to drop`.

It reads an admin login per server from the environment, set from the AgentC Secret Broker or CI secrets and never from a file in the repository:

- `GRANT_PG_ADMIN_URL=postgres://USER:PASSWORD@HOST:5432/postgres`: a role with `CREATEROLE` and `CREATEDB`.
- `GRANT_MYSQL_ADMIN_URL=mysql://USER:PASSWORD@HOST:3306`: a user with `CREATE USER`, `SELECT` on `mysql.*` for visibility into other accounts’ schema grants, and `ALL PRIVILEGES ... WITH GRANT OPTION` on `` `grant\_spec\_%`.* `` (MySQL 8.0.21 or later).

An admin that logs in over a local socket without a password names the socket in the URL (`postgres://USER@localhost:5432/postgres?host=/tmp`, `mysql://USER@localhost:3306?socket=/tmp/mysql.sock`); the run's own login still connects over TCP with its password.

```sh
PATH="$(brew --prefix postgresql@17)/bin:$PATH" CRYSTAL=crystal-alpha \
  scripts/shared_server_specs.rb run -- scripts/spec-groups.sh pg mysql
scripts/shared_server_specs.rb list    # runs of ours still on the servers
```

`ruby scripts/shared_server_specs_test.rb` checks the naming rules and the refusal of hostile names everywhere (CI runs it), and on each server whose admin login is set the cleanup after a passing, failing and TERM-stopped run, a command that ignores TERM, a run killed with its process group and then swept, and a run whose name is already taken.

## Running tests
Grant uses Crystal's built in test framework. The tests can be run either within a [dockerized testing environment](#docker-setup) or [locally](#local-setup). 

The test suite depends on access to a PostgreSQL, MySQL, and SQLite database to ensure the adapters work as intended.

### Docker setup

There is a self-contained testing environment provided via the `docker-compose.yml` file in this repository.
We are testing against multiple databases so you have to specify which docker-compose file you would like to use.

- You can find postgres versions at https://hub.docker.com/_/postgres/
- You can find mysql versions at https://hub.docker.com/_/mysql/

After you have docker installed do the following to run tests:
#### Environment variable setup
##### Option 1
Copy `.env.example` to `.env` (which git ignores), fill in your values, then export it with `$ source ./export.sh` or `$ source .env`.

##### Option 2
Copy `.env.example` to `.env` and modify it; docker-compose loads `.env` by default. The `.env` file can either be copied to the same directory as the docker-compose.{database_type}.yml files or passed as an option to the docker-compose commands `--env-file ./foo/.env`.

#### First run
> Replace "{database_type}" with "mysql" or "pg" or "sqlite". 

```
$ docker-compose -f docker/docker-compose.{database_type}.yml build spec
$ docker-compose -f docker/docker-compose.{database_type}.yml run spec
```

#### Subsequent runs

```
$ docker-compose -f docker/docker-compose.{database_type}.yml run spec
```

#### Cleanup

If you're done testing and you'd like to shut down and clean up the docker dependences run the following:

```
$ docker-compose -f docker/docker-compose.{database_type}.yml down
```

#### Run all

To run the specs for each database adapter use `./spec/run_all_specs.sh`.    This will build and run each adapter, then cleanup after itself.

### Local setup

If you'd like to test without docker you can do so by following the instructions below:

1. Install dependencies with `$ shards install `
2. Copy `.env.example` to `.env` and update it with appropriate ENV variables, or create appropriate databases.
3. Setup databases:

#### PostgreSQL

```sql
CREATE USER grant WITH PASSWORD 'password';

CREATE DATABASE grant_db;

GRANT ALL PRIVILEGES ON DATABASE grant_db TO grant;
```

#### MySQL

```sql
CREATE USER 'grant'@'localhost' IDENTIFIED BY 'password';

CREATE DATABASE grant_db;

GRANT ALL PRIVILEGES ON grant_db.* TO 'grant'@'localhost' WITH GRANT OPTION;
```

4. Export `.env` with `$ source ./export.sh` or `$ source .env`.
5. `$ crystal spec`

[MIT license](LICENSE)

<p align="center">
<a href="https://amberframework.org">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/brand/amber-lockup-dark.svg">
  <img src="docs/brand/amber-lockup-light.svg" height="64" alt="Amber Framework">
</picture>
</a>
</p>
