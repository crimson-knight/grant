---
title: "Installation and Setup"
category: "core-features"
subcategory: "getting-started"
tags: ["installation", "setup", "configuration", "database", "orm"]
complexity: "beginner"
version: "1.0.0"
prerequisites: []
related_docs: ["database-setup.md", "first-model.md", "quick-start.md"]
last_updated: "2025-01-13"
estimated_read_time: "5 minutes"
use_cases: ["web-development", "api-building", "database-applications"]
database_support: ["postgresql", "mysql", "sqlite"]
---

# Installation and Setup

Grant is a powerful ORM (Object-Relational Mapping) library for Crystal, originally designed for the [Amber](https://github.com/amberframework/amber) framework but compatible with any Crystal web framework including Kemal.

## Prerequisites

- `crystal-alpha`, the Crystal compiler the Amber V2 guides use. These pages
  are checked with it. Install it with
  `brew install crimson-knight/agent-crystal/agent-crystal`. Grant itself needs
  Crystal 1.19.0 or newer (the `crystal:` constraint in Grant's `shard.yml`).
- Minecart, which installs shards and records their checksums:
  `brew install amberframework/amber_cli/minecart`.
- Access to one of the supported databases:
  - PostgreSQL 9.5+ (for ON CONFLICT support)
  - MySQL 5.6+ (for ON DUPLICATE KEY UPDATE)
  - SQLite 3.24.0+ (for ON CONFLICT support, enforced at runtime)

## Installation

In an Amber app, first read the newest section of the [changelog](../../CHANGELOG.md): it names the Amber release that
needs another Grant version.

Create a project (`crystal-alpha init app my_app`, then `cd my_app`) and add Grant to its `shard.yml`:

```yaml
dependencies:
  grant:
    github: crimson-knight/grant
    commit: 2d187a4f2e6a9daa7664a34aa90c6786dc3f46b2 # v0.32.6

  # PostgreSQL and SQLite drivers ship inside Grant. Add this only for MySQL:
  mysql:
    github: crimson-knight/crystal-mysql
    commit: afe68eb535ab65347aaf4ad1b46409a05f6214d5 # v0.22.2
```

Then install the dependencies:

```bash
minecart install
```

`minecart install` writes `shard.lock` with each dependency's version and
sha256 checksum. Commit that file: later installs stop if a download does not
match it. The checksum of `grant` is also in its
[release notes](https://github.com/crimson-knight/grant/releases). Minecart
installs with `brew install amberframework/amber_cli/minecart`. Crystal's own
`shards install` works too, without the checksums.

## Basic Configuration

### 1. Register a Database Connection

Require Grant, then the adapter for your database, then register the connection. Do this before requiring your models. Use the block for your database:

```crystal
# For PostgreSQL
require "grant"
require "grant/adapter/pg"

Grant::Connections << Grant::Adapter::Pg.new(
  name: "pg",
  url: "postgresql://grant_user:your_password@localhost/grant_db"
)
```

```crystal
# For MySQL
require "grant"
require "grant/adapter/mysql"

Grant::Connections << Grant::Adapter::Mysql.new(
  name: "mysql",
  url: "mysql://grant_user:your_password@127.0.0.1/grant_db"
)
```

```crystal
# For SQLite
require "grant"
require "grant/adapter/sqlite"

Grant::Connections << Grant::Adapter::Sqlite.new(
  name: "sqlite",
  url: "sqlite3://./database.db"
)
```

### 2. Environment-Based Configuration

For production applications, use environment variables:

```crystal
# config/database.cr
database_url = ENV["DATABASE_URL"]

Grant::Connections << Grant::Adapter::Pg.new(
  name: "primary",
  url: database_url
)
```

### 3. Multiple Database Support

Grant supports multiple database connections:

```crystal
# Primary database
Grant::Connections << Grant::Adapter::Pg.new(
  name: "primary",
  url: ENV["PRIMARY_DATABASE_URL"]
)

# Read replica
Grant::Connections << Grant::Adapter::Pg.new(
  name: "replica", 
  url: ENV["REPLICA_DATABASE_URL"]
)

# Analytics database
Grant::Connections << Grant::Adapter::Pg.new(
  name: "analytics",
  url: ENV["ANALYTICS_DATABASE_URL"]
)
```

## Database Setup

### PostgreSQL Setup

```sql
-- Create user
CREATE USER grant_user WITH PASSWORD 'your_password';

-- Create database
CREATE DATABASE grant_db OWNER grant_user;

-- For UUID support (optional)
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
```

### MySQL Setup

```sql
-- Create user. Grant connects over TCP, and an account for 127.0.0.1 matches
-- that connection whether or not the server resolves host names.
CREATE USER 'grant_user'@'127.0.0.1' IDENTIFIED BY 'your_password';

-- Create database
CREATE DATABASE grant_db CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

-- Grant privileges
GRANT ALL PRIVILEGES ON grant_db.* TO 'grant_user'@'127.0.0.1';
FLUSH PRIVILEGES;
```

### SQLite Setup

SQLite requires minimal setup:

```bash
# Create database file (automatic when connecting)
touch ./database.db

# Ensure SQLite version is 3.24.0+
sqlite3 --version
```

## Testing Your Setup

Put the connection block for your database in `src/my_app.cr`, and add a model below it:

```crystal
class TestModel < Grant::Base
  connection sqlite # the name your connection was registered with: pg, mysql or sqlite
  table test_models

  column id : Int64, primary: true
  column name : String
  timestamps
end

TestModel.migrator.drop_and_create # creates the test_models table
saved = TestModel.create!(name: "Hello from Grant")
puts "Read back: #{TestModel.find!(saved.id).name}"
```

Run it:

```bash
crystal-alpha run src/my_app.cr
# Read back: Hello from Grant
```

## Development vs Production

### Development Environment

Keep the URLs in a `.env` file that git ignores:

```bash
# .env
DATABASE_URL=postgresql://localhost/grant_dev
TEST_DATABASE_URL=postgresql://localhost/grant_test
```

Load it into your shell before running the app:

```bash
set -a; source .env; set +a
```

### Production Environment

For production deployments:

1. **Use connection pooling** (handled automatically by Grant)
2. **Set appropriate timeouts** for your database
3. **Use SSL connections** when possible
4. **Configure read replicas** for scaling

Example production configuration:

```crystal
Grant::ConnectionRegistry.establish_connection(
  database: "primary",
  adapter: Grant::Adapter::Pg,
  url: ENV["DATABASE_URL"],
  pool_size: ENV.fetch("DB_POOL_SIZE", "25").to_i,
  checkout_timeout: 5.seconds,
  retry_attempts: 3,
  retry_delay: 0.2.seconds
)
```

## Docker Setup

For containerized development, use the provided Docker configuration:

```yaml
# docker-compose.yml
version: '3.8'
services:
  db:
    image: postgres:14
    environment:
      POSTGRES_USER: grant
      POSTGRES_PASSWORD: password
      POSTGRES_DB: grant_db
    ports:
      - "5432:5432"
  
  app:
    build: .
    depends_on:
      - db
    environment:
      DATABASE_URL: postgresql://grant:password@db/grant_db
```

## Troubleshooting

### Common Issues

1. **SQLite version too old**: Grant requires SQLite 3.24.0+. Update your system's SQLite or use a newer Docker image.

2. **Connection refused**: Ensure your database server is running and accessible.

3. **Authentication failed**: Verify credentials and that the user has proper permissions.

4. **Shard installation fails**: Clear the cache with `rm -rf lib/ .shards/` and try again.

### Getting Help

- [GitHub Issues](https://github.com/crimson-knight/grant/issues)
- [Crystal Forum](https://forum.crystal-lang.org/)
- [Amber Gitter Chat](https://gitter.im/amberframework/amber)

## Next Steps

- [Create your first model](first-model.md)
- [Learn about CRUD operations](../core-features/crud-operations.md)
- [Explore querying](../core-features/querying-and-scopes.md)
- [Set up relationships](../core-features/relationships.md)