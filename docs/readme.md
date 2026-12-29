# Documentation

## Getting Started

### Installation

You need `crystal-alpha` and Minecart; [Installation](getting-started/installation.md#prerequisites)
shows how to install both. Create a project (`crystal-alpha init app my_app`,
then `cd my_app`), add this library to the dependencies in its `shard.yml`, and
run `minecart install`. This can be used with any framework but was originally
designed to work with the amber framework in mind. This library will work
with Kemal or any other framework as well. In an Amber app, first read the newest
section of the [changelog](../CHANGELOG.md): it names the Amber release that
needs another Grant version.

```yaml
dependencies:
  grant:
    github: crimson-knight/grant
    commit: 2d187a4f2e6a9daa7664a34aa90c6786dc3f46b2 # v0.32.6

  # Only MySQL needs a driver shard; PostgreSQL and SQLite drivers ship inside Grant.
  mysql:
    github: crimson-knight/crystal-mysql
    commit: afe68eb535ab65347aaf4ad1b46409a05f6214d5 # v0.22.2
```

`minecart install` writes `shard.lock` with each dependency's version and
sha256 checksum. Commit that file: later installs stop if a download does not
match it. The checksum of `grant` is also in its
[release notes](https://github.com/crimson-knight/grant/releases). Minecart
installs with `brew install amberframework/amber_cli/minecart`. Crystal's own
`shards install` works too, without the checksums.

### Register a Connection

Next you will need to register a connection. This should be one of the first things in your main Crystal file, after Grant and the adapter are required and before your models. The URL below is the database and user that [MySQL Setup](getting-started/installation.md#mysql-setup) creates.

```crystal
require "grant"
require "grant/adapter/mysql"

Grant::Connections << Grant::Adapter::Mysql.new(name: "mysql", url: "mysql://grant_user:your_password@127.0.0.1/grant_db")

# Rest of code...
```

Supported adapters include: `Mysql, Pg, and Sqlite`.

#### Database Version Requirements

Grant requires modern database versions for full feature support:

- **PostgreSQL**: 9.5+ (for ON CONFLICT support)
- **MySQL**: 5.6+ (for ON DUPLICATE KEY UPDATE)  
- **SQLite**: 3.24.0+ (for ON CONFLICT support, enforced at runtime)

Note: For SQLite, the library will automatically check the version on startup and raise an error if using a version older than 3.24.0. This ensures proper support for upsert operations using the modern `ON CONFLICT` syntax.

### Example Model

Here is an example Grant model using the connection registered above.

```crystal
class Post < Grant::Base
  connection mysql
  table posts # Name of the table to use for the model, defaults to class name snake cased

  column id : Int64, primary: true # Primary key, defaults to AUTO INCREMENT
  column name : String? # Nilable field
  column body : String # Not nil field
end
```

Create the table, then save a post and read it back. Put the connection, the
model and these lines in `src/my_app.cr`, in that order, and run it with
`crystal-alpha run src/my_app.cr`:

```crystal
Post.migrator.drop_and_create
post = Post.create!(name: "First post", body: "Hello from Grant")
puts Post.find!(post.id).body # => Hello from Grant
```

## Additional Documentation

[ActiveRecord 8 parity tracker](./PARITY.md) - generated feature status, evidence, gaps, and prioritized missing features

[Models](./models.md)

[CRUD](./crud.md)

[Querying](./querying.md)

[Relationships](./relationships.md)

[Validation](./validations.md)

[Callbacks](./callbacks.md)

[Migrations](./migrations.md)

[PostgreSQL Schema Tenancy](./schema_tenancy.md) - Apartment-compatible schema-per-tenant connection scoping

[Imports](./imports.md)

[Dirty Tracking](./dirty_tracking.md) - Track changes to model attributes

[Polymorphic Associations](./polymorphic_associations.md) - Associations that can belong to multiple models

[Advanced Associations](./advanced_associations.md) - Dependent options, counter cache, touch, and more

[Enum Attributes](./enum_attributes.md) - Rails-style enum attributes with helper methods

[Built-in Validators](./built_in_validators.md) - Common validators for format, length, numericality, and more

[Attribute API](./attribute_api.md) - Flexible attributes with virtual fields, defaults, and custom types

[Convenience Methods](./convenience_methods.md) - Rails-style convenience methods like toggle, increment, and decrement

[Instrumentation](./instrumentation.md) - Built-in logging, query analysis, and performance monitoring

[Data Normalization](./normalization.md) - Automatic data normalization before validation

[Value Objects](./value_objects.md) - Domain-Driven Design aggregations for composing columns into objects

## Releasing

[Releasing Grant](./RELEASING.md) has the steps. The parity generator they run
refuses to replace an existing `docs/parity/<version>.md` snapshot.
