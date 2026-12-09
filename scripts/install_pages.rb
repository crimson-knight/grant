#!/usr/bin/ruby
# frozen_string_literal: true

# Follows each install page in a new, empty folder: makes the app the page
# describes from its own shard.yml, Crystal and SQL blocks, installs with
# Minecart, and runs it to saved and read-back records.
#
#   ruby scripts/install_pages.rb sqlite pg mysql   # the databases to run
#
# PostgreSQL and MySQL are reached as the pages write them
# (grant_user:your_password@localhost/grant_db, and 127.0.0.1 for MySQL). Set:
#   INSTALL_PAGES_PSQL    a command that runs SQL from stdin as a PostgreSQL superuser
#   INSTALL_PAGES_MYSQL   a command that runs SQL from stdin as MySQL root
#   INSTALL_PAGES_PG_PORT, INSTALL_PAGES_MYSQL_PORT   only for servers off the default ports
#   CRYSTAL               the compiler the pages' `crystal` means (default crystal-alpha)
# Each database the setup SQL creates is dropped at the end.
# Ruby 2.6 or later, standard library only.
require 'fileutils'
require 'open3'
require 'tmpdir'

class InstallPages
  ROOT = File.expand_path('..', __dir__)
  CRYSTAL = ENV.fetch('CRYSTAL', 'crystal-alpha')

  def initialize(databases)
    @databases = databases
    @failures = []
  end

  def run
    Dir.mktmpdir('install-pages') do |scratch|
      @scratch = scratch
      quick_start if run?('sqlite')
      blog_quick_start if run?('sqlite')
      installation
      migrations
      readme if run?('mysql')
      monorepo
    end
  ensure
    drop_databases
  end

  def failures
    @failures
  end

  private

  def run?(database)
    @databases.include?(database)
  end

  # ---- pages ---------------------------------------------------------------

  def quick_start
    page = 'docs/quick_start.md'
    new_app(page, 'my_app', yaml(page, 0)) do
      write('src/my_app.cr', crystal(page).join("\n"))
      expect(page, crystal_run('src/my_app.cr'), 'Notes on the Engine')
      expect(page, sqlite('app.db', 'SELECT title FROM books ORDER BY id'), "Notes on the Engine\nBook One\nBook Two")
    end
  end

  def blog_quick_start
    page = 'docs/getting-started/quick-start.md'
    new_app(page, 'my_blog', yaml(page, 0)) do
      named_blocks(page).each { |path, code| write(path, code) }
      expect(page, crystal_run('src/migrations.cr', '--', '--migrate'), 'Tables created successfully!')
      expect(page, crystal_run('src/my_blog.cr'), 'Created post: Getting Started with Grant ORM', 'Crystal posts: 1',
             '(1 comments)')
      expect(page, sqlite('blog.db', 'SELECT title FROM posts'), 'Getting Started with Grant ORM')
    end
  end

  # One app per database: the page's connection block, then its test model.
  def installation
    page = 'docs/getting-started/installation.md'
    blocks = crystal(page)
    model = blocks.find { |code| code.include?('class TestModel') }
    { 'pg' => 0, 'mysql' => 1, 'sqlite' => 2 }.each do |database, index|
      next unless run?(database)

      setup_sql(database, sql(page, database == 'pg' ? 0 : 1)) unless database == 'sqlite'
      new_app("#{page} (#{database})", 'my_app', yaml(page, 0)) do
        write('src/my_app.cr', "#{local_ports(blocks[index])}\n#{model.sub('connection sqlite', "connection #{database}")}")
        expect("#{page} (#{database})", crystal_run('src/my_app.cr'), 'Read back: Hello from Grant')
      end
    end
  end

  def readme
    page = 'docs/readme.md'
    setup_sql('mysql', sql('docs/getting-started/installation.md', 1))
    url = local_ports('mysql://grant_user:your_password@127.0.0.1/grant_db')
    new_app(page, 'my_app', yaml(page, 0)) do
      write('src/my_app.cr', crystal(page).join("\n").sub('YOUR_DATABASE_URL', url))
      expect(page, crystal_run('src/my_app.cr'), 'Hello from Grant')
    end
  end

  # The page shows the files; section 5's snippet runs inside each target with
  # a tenant id and its tables, which the page leaves to the app.
  def monorepo
    page = 'docs/monorepo_cross_device.md'
    return unless run?('sqlite') || run?('pg')

    new_folder(page, 'my_app') do
      write('shard.yml', yaml(page, 0))
      named_blocks(page).each { |path, code| write(path, code) }
      blocks = crystal(page)
      shell(page, 'minecart', 'install')
      %w[mobile desktop web].each { |target| shell(page, 'minecart', 'build', target) }
      snippet = blocks.find { |code| code.include?('Grant::Tenant.with(current_tenant_id)') }
      try = "current_tenant_id = 1_i64\nUser.migrator.drop_and_create\nTodo.migrator.drop_and_create\n#{snippet}\n" \
            "puts \"todos: \#{Todo.unscoped.count}\"\n"
      if run?('sqlite')
        write('src/entrypoints/try_mobile.cr', "#{read('src/entrypoints/mobile.cr')}\n#{try}")
        expect("#{page} (sqlite)", crystal_run('src/entrypoints/try_mobile.cr'), 'todos: 1')
      end
      if run?('pg')
        write('src/entrypoints/try_web.cr', "#{read('src/entrypoints/web.cr')}\n#{try}")
        url = local_ports('postgresql://grant_user:your_password@localhost/grant_db')
        expect("#{page} (pg)", crystal_run('src/entrypoints/try_web.cr', env: { 'DATABASE_URL' => url }), 'todos: 1')
      end
    end
  end

  def migrations
    page = 'docs/advanced/data-management/migrations.md'
    migration = sql('docs/migrations.md', 0)
    { 'pg' => 'postgresql', 'mysql' => 'mysql' }.each do |database, scheme|
      next unless run?(database)

      new_app("#{page} (#{database})", 'my_app', yaml(page, 0)) do
        write('shard.override.yml', yaml(page, 1))
        shell(page, *bash_command(page, 'minecart install --skip-postinstall'))
        runner = crystal(page).first
        runner = runner.sub('grant/adapter/pg', 'grant/adapter/mysql') if database == 'mysql'
        write('db/micrate.cr', runner)
        FileUtils.mkdir_p('bin')
        shell(page, CRYSTAL, 'build', 'db/micrate.cr', '-o', 'bin/micrate')
        host = database == 'mysql' ? '127.0.0.1' : 'localhost' # as installation.md writes each URL
        url = { 'DATABASE_URL' => local_ports("#{scheme}://grant_user:your_password@#{host}/grant_db") }
        shell(page, 'bin/micrate', 'scaffold', 'create_posts', env: url)
        # The page's migration is PostgreSQL SQL; MySQL takes its own types.
        migration = migration.sub('BIGSERIAL', 'BIGINT AUTO_INCREMENT').gsub(/VARCHAR(?!\()/, 'VARCHAR(255)') if database == 'mysql'
        write(Dir['db/migrations/*.sql'].first, migration)
        expect("#{page} (#{database})", shell(page, 'bin/micrate', 'up', env: url), 'OK')
        expect("#{page} (#{database})", shell(page, 'bin/micrate', 'status', env: url), 'create_posts.sql')
        expect("#{page} (#{database})", shell(page, 'bin/micrate', 'down', env: url), 'OK')
      end
    end
  end

  # ---- reading pages -------------------------------------------------------

  def blocks(page, language)
    File.read(File.join(ROOT, page), encoding: 'UTF-8').scan(/^```#{language}\n(.*?)^```/m).flatten
  end

  def yaml(page, index)
    blocks(page, 'yaml').fetch(index)
  end

  def crystal(page)
    blocks(page, 'crystal')
  end

  def sql(page, index)
    blocks(page, 'sql').fetch(index)
  end

  # The bash block line that starts with *start*, as written.
  def bash_command(page, start)
    line = blocks(page, 'bash').join.lines.map(&:strip).find { |text| text.start_with?(start) }
    raise "#{page}: no command starting with #{start}" unless line

    line.split
  end

  # Crystal blocks that name their file: "Create `src/db.cr`:", or a first
  # line comment such as "# src/models.cr".
  def named_blocks(page)
    text = File.read(File.join(ROOT, page), encoding: 'UTF-8')
    text.to_enum(:scan, /^```crystal\n(.*?)^```/m).map { Regexp.last_match }.map do |match|
      code = match[1]
      before = text[0...match.begin(0)].lines.last(3).join
      path = before[/(?:Create|Replace the contents of) `((?:src|db)\/[\w\/]+\.cr)`/, 1] ||
             code.lines.first.to_s[/\A# ((?:src|db)\/[\w\/]+\.cr)\b/, 1]
      [path, code] if path
    end.compact
  end

  # ---- running -------------------------------------------------------------

  def new_folder(label, name)
    folder = File.join(@scratch, label.tr('/ ()', '----'), name)
    FileUtils.mkdir_p(folder)
    Dir.chdir(folder) { yield }
  rescue StandardError => e
    fail_page(label, e.message)
  end

  def new_app(label, name, dependencies)
    parent = File.join(@scratch, label.tr('/ ()', '----'))
    FileUtils.mkdir_p(parent)
    Dir.chdir(parent) { shell(label, CRYSTAL, 'init', 'app', name) }
    Dir.chdir(File.join(parent, name)) do
      File.write('shard.yml', "#{File.read('shard.yml')}\n#{dependencies}")
      shell(label, 'minecart', 'install') unless label.include?('migrations')
      lock = File.read('shard.lock') if File.exist?('shard.lock')
      raise 'shard.lock has an entry without a checksum' if lock && lock.scan('git:').size != lock.scan('checksum:').size

      yield
    end
  rescue StandardError => e
    fail_page(label, e.message)
  end

  def crystal_run(file, *arguments, env: {})
    shell(file, CRYSTAL, 'run', file, *arguments, env: env)
  end

  def shell(label, *command, env: {})
    output, status = Open3.capture2e(env, *command)
    raise "`#{command.join(' ')}` failed:\n#{output}" unless status.success?

    puts "ok   #{label}: #{command.join(' ')}"
    output
  end

  def sqlite(file, query)
    shell(file, 'sqlite3', file, query)
  end

  def expect(label, output, *list_of_texts)
    missing = list_of_texts.reject { |text| output.include?(text) }
    raise "#{label}: output lacks #{missing.inspect}:\n#{output}" unless missing.empty?

    puts "PASS #{label}: #{list_of_texts.join(' | ')}"
  end

  def fail_page(label, message)
    @failures << label
    puts "FAIL #{label}\n#{message}"
  end

  def write(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def read(path)
    File.read(path)
  end

  def local_ports(text)
    text = text.gsub('@localhost/', "@localhost:#{ENV['INSTALL_PAGES_PG_PORT']}/") if ENV['INSTALL_PAGES_PG_PORT'] && text.include?('postgresql://')
    text = text.gsub('@127.0.0.1/', "@127.0.0.1:#{ENV['INSTALL_PAGES_MYSQL_PORT']}/") if ENV['INSTALL_PAGES_MYSQL_PORT'] && text.include?('mysql://')
    text
  end

  # ---- databases -----------------------------------------------------------

  def setup_sql(database, text)
    @created ||= []
    return if @created.include?(database)

    command = ENV.fetch(database == 'pg' ? 'INSTALL_PAGES_PSQL' : 'INSTALL_PAGES_MYSQL')
    output, status = Open3.capture2e(*command.split, stdin_data: text)
    raise "#{database} setup SQL failed:\n#{output}" unless status.success?

    @created << database
  end

  def drop_databases
    (@created || []).each do |database|
      command = ENV.fetch(database == 'pg' ? 'INSTALL_PAGES_PSQL' : 'INSTALL_PAGES_MYSQL')
      drop = database == 'pg' ? "DROP DATABASE IF EXISTS grant_db;\nDROP USER IF EXISTS grant_user;\n" : "DROP DATABASE IF EXISTS grant_db;\nDROP USER IF EXISTS 'grant_user'@'127.0.0.1';\n"
      Open3.capture2e(*command.split, stdin_data: drop)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  databases = ARGV
  abort 'usage: ruby scripts/install_pages.rb sqlite|pg|mysql ...' if databases.empty? || !(databases - %w[sqlite pg mysql]).empty?

  pages = InstallPages.new(databases)
  pages.run
  abort "Pages that failed: #{pages.failures.join(', ')}" unless pages.failures.empty?
  puts 'Every install page ran.'
end
