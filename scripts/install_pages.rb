#!/usr/bin/ruby
# frozen_string_literal: true

# Follows each install page in a new, empty folder, taking every command,
# file and SQL statement from the page itself: it creates the app with the
# page's `crystal-alpha init`, writes the page's shard.yml and Crystal files,
# installs with the page's `minecart install`, runs the page's commands, and
# checks for the saved and read-back records the page shows.
#
#   ruby scripts/install_pages.rb sqlite pg mysql   # the databases to run
#
# PostgreSQL and MySQL are reached with the URLs the pages write. Set:
#   INSTALL_PAGES_PSQL    a command that runs SQL from stdin as a PostgreSQL superuser
#   INSTALL_PAGES_MYSQL   a command that runs SQL from stdin as MySQL root
#   INSTALL_PAGES_PG_PORT, INSTALL_PAGES_MYSQL_PORT   only for servers off the default ports
# Each database and user the setup SQL creates is dropped at the end.
# Ruby 2.6 or later, standard library only.
require 'fileutils'
require 'open3'
require 'tmpdir'

class InstallPages
  ROOT = File.expand_path('..', __dir__)
  INSTALLATION = 'docs/getting-started/installation.md'

  attr_reader :failures

  def initialize(databases)
    @databases = databases
    @failures = []
    @created = []
  end

  def run
    toolchain_list_in_migrations_page
    Dir.mktmpdir('install-pages') do |scratch|
      @scratch = scratch
      quick_start if run?('sqlite')
      blog_quick_start if run?('sqlite')
      installation
      migrations
      readme if run?('mysql')
      monorepo if run?('sqlite') && run?('pg')
    end
  ensure
    drop_databases
  end

  private

  def run?(database)
    @databases.include?(database)
  end

  # ---- pages ---------------------------------------------------------------

  def quick_start
    page = 'docs/quick_start.md'
    in_new_app(page, inline(page, 'crystal-alpha init app'), yaml(page, 0), page) do
      write('src/my_app.cr', crystal(page).join("\n"))
      expect(page, shell(page, inline(page, 'crystal-alpha run')), 'Notes on the Engine')
      expect(page, shell(page, 'sqlite3 app.db "SELECT title FROM books ORDER BY id"'), "Notes on the Engine\nBook One\nBook Two")
    end
  end

  def blog_quick_start
    page = 'docs/getting-started/quick-start.md'
    in_new_app(page, line(page, 'crystal-alpha init app'), yaml(page, 0), page) do
      named_blocks(page).each { |path, code| write(path, code) }
      expect(page, shell(page, line(page, 'crystal-alpha run src/migrations.cr')), 'Tables created successfully!')
      expect(page, shell(page, line(page, 'crystal-alpha run src/my_blog.cr')),
             'Created post: Getting Started with Grant ORM', 'Crystal posts: 1', '(1 comments)')
    end
  end

  # One app per database: the page's connection block, then its test model,
  # whose comment says to name that connection.
  def installation
    page = INSTALLATION
    blocks = crystal(page)
    model = blocks.find { |code| code.include?('class TestModel') }
    { 'pg' => 0, 'mysql' => 1, 'sqlite' => 2 }.each do |database, index|
      next unless run?(database)

      label = "#{page} (#{database})"
      set_up(database)
      in_new_app(label, inline(page, 'crystal-alpha init app'), yaml(page, 0), page) do
        write('src/my_app.cr', "#{local_ports(blocks[index])}\n#{model.sub('connection sqlite', "connection #{database}")}")
        expect(label, shell(label, line(page, 'crystal-alpha run')), 'Read back: Hello from Grant')
      end
    end
  end

  # The readme names no project command; it is the one installation.md gives.
  def readme
    page = 'docs/readme.md'
    set_up('mysql')
    in_new_app(page, inline(INSTALLATION, 'crystal-alpha init app'), yaml(page, 0), page) do
      write('src/my_app.cr', local_ports(crystal(page).join("\n")))
      expect(page, shell(page, line(INSTALLATION, 'crystal-alpha run')), 'Hello from Grant')
    end
  end

  def monorepo
    page = 'docs/monorepo_cross_device.md'
    set_up('pg')
    in_new_folder(page, 'my_app') do
      write('shard.yml', yaml(page, 0))
      named_blocks(page).each { |path, code| write(path, code) }
      shell(page, line(page, 'minecart install'))
      runs = bash_lines(page).select { |text| text.include?('./bin/') }
      raise "#{page}: expected three run commands, found #{runs.size}" unless runs.size == 3

      runs.each do |command|
        expect(page, shell(page, local_ports(command)), "#{command[/build (\w+)/, 1]}: 1 open todo")
      end
    end
  end

  # The runner's adapter comes from the page's `# or mysql, sqlite` comment.
  def migrations
    page = 'docs/advanced/data-management/migrations.md'
    { 'pg' => 'BIGSERIAL', 'mysql' => 'AUTO_INCREMENT' }.each do |database, marker|
      next unless run?(database)

      label = "#{page} (#{database})"
      set_up(database)
      in_new_app(label, inline(INSTALLATION, 'crystal-alpha init app'), yaml(page, 0), nil) do
        write('shard.override.yml', yaml(page, 1))
        shell(label, line(page, 'minecart install'))
        runner = named_blocks(page).to_h.fetch('db/micrate.cr')
        runner = runner.sub('grant/adapter/pg', 'grant/adapter/mysql') if database == 'mysql'
        write('db/micrate.cr', runner)
        shell(label, line(page, 'mkdir -p bin'))
        shell(label, line(page, 'crystal-alpha build db/micrate.cr'))
        export = line(page, database == 'pg' ? 'export DATABASE_URL=postgresql' : '# MySQL: export DATABASE_URL=')
        url = { 'DATABASE_URL' => local_ports(export[/DATABASE_URL=(\S+)/, 1]) }
        shell(label, line(page, 'bin/micrate scaffold'), env: url)
        write(Dir['db/migrations/*_create_posts.sql'].first, sql(page).find { |text| text.include?('CREATE TABLE posts') && text.include?(marker) })
        expect(label, shell(label, line(page, 'bin/micrate up'), env: url), 'OK')
        expect(label, shell(label, line(page, 'bin/micrate status'), env: url), 'create_posts.sql')
        expect(label, shell(label, line(page, 'bin/micrate down'), env: url), 'OK')
      end
    end
  end

  # The migrations page's CI example pins the same Homebrew packages as this
  # workflow (scripts/install_pages_toolchain.txt).
  def toolchain_list_in_migrations_page
    page = 'docs/advanced/data-management/migrations.md'
    shown = text_of(page)[/<<'PINS'\n(.*?)^\s*PINS\n/m, 1].to_s.lines.map(&:strip).reject(&:empty?)
    pinned = File.read(File.join(ROOT, 'scripts/install_pages_toolchain.txt')).lines.map(&:strip).reject(&:empty?)
    return puts("PASS #{page}: its Homebrew pins equal scripts/install_pages_toolchain.txt") if shown == pinned

    fail_page(page, "its Homebrew pin list differs from scripts/install_pages_toolchain.txt:\n#{(shown - pinned) + (pinned - shown)}")
  end

  # ---- reading pages -------------------------------------------------------

  def text_of(page)
    File.read(File.join(ROOT, page), encoding: 'UTF-8')
  end

  def blocks(page, language)
    text_of(page).scan(/^```#{language}\n(.*?)^```/m).flatten
  end

  def yaml(page, index)
    blocks(page, 'yaml').fetch(index)
  end

  def crystal(page)
    blocks(page, 'crystal')
  end

  def sql(page)
    blocks(page, 'sql')
  end

  def bash_lines(page)
    blocks(page, 'bash').join.lines.map(&:strip).reject(&:empty?)
  end

  # The first bash line that starts with *start*, as written.
  def line(page, start)
    found = bash_lines(page).find { |text| text.start_with?(start) }
    raise "#{page}: no command starting with #{start.inspect}" unless found

    found
  end

  # A command the page gives in running text: `crystal-alpha run src/my_app.cr`.
  def inline(page, start)
    found = text_of(page)[/`(#{Regexp.escape(start)}[^`]*)`/, 1]
    raise "#{page}: no `#{start} ...` in the text" unless found

    found
  end

  # Crystal blocks that name their file: "Create `src/db.cr`:", or a first
  # line comment such as "# src/models.cr".
  def named_blocks(page)
    text = text_of(page)
    text.to_enum(:scan, /^```crystal\n(.*?)^```/m).map { Regexp.last_match }.map do |match|
      code = match[1]
      before = text[0...match.begin(0)].lines.last(3).join
      path = before[/(?:Create|Replace the contents of) `((?:src|db)\/[\w\/]+\.cr)`/, 1] ||
             code.lines.first.to_s[/\A# ((?:src|db)\/[\w\/]+\.cr)\b/, 1]
      [path, code] if path
    end.compact
  end

  # ---- running -------------------------------------------------------------

  # Creates the app with *init* (`crystal-alpha init app NAME`), adds the
  # page's dependencies to its shard.yml and, when *install_page* is given,
  # runs that page's `minecart install`.
  def in_new_app(label, init, dependencies, install_page)
    parent = File.join(@scratch, label.tr('/ ()', '----'))
    FileUtils.mkdir_p(parent)
    Dir.chdir(parent) { shell(label, init) }
    Dir.chdir(File.join(parent, init.split.last)) do
      File.write('shard.yml', "#{File.read('shard.yml')}\n#{dependencies}")
      if install_page
        shell(label, inline_or_line(install_page, 'minecart install'))
        lock = File.read('shard.lock')
        raise 'shard.lock has an entry without a checksum' unless lock.scan('git:').size == lock.scan('checksum:').size
      end
      yield
    end
  rescue StandardError => e
    fail_page(label, e.message)
  end

  def in_new_folder(label, name)
    folder = File.join(@scratch, label.tr('/ ()', '----'), name)
    FileUtils.mkdir_p(folder)
    Dir.chdir(folder) { yield }
  rescue StandardError => e
    fail_page(label, e.message)
  end

  def inline_or_line(page, start)
    line(page, start)
  rescue RuntimeError
    inline(page, start)
  end

  # Runs one line the page gives, as bash runs it.
  def shell(label, command, env: {})
    output, status = Open3.capture2e(env, 'bash', '-c', command)
    raise "`#{command}` failed:\n#{output}" unless status.success?

    puts "ok   #{label}: #{command}"
    output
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

  def local_ports(text)
    pg_port = ENV['INSTALL_PAGES_PG_PORT']
    mysql_port = ENV['INSTALL_PAGES_MYSQL_PORT']
    text = text.gsub('@localhost/grant_db', "@localhost:#{pg_port}/grant_db") if pg_port
    text = text.gsub('@127.0.0.1/grant_db', "@127.0.0.1:#{mysql_port}/grant_db") if mysql_port
    text
  end

  # ---- databases -----------------------------------------------------------

  # Runs installation.md's setup SQL for *database* once.
  def set_up(database)
    return if database == 'sqlite' || @created.include?(database)

    index = database == 'pg' ? 0 : 1
    output, status = Open3.capture2e(*database_command(database), stdin_data: sql(INSTALLATION).fetch(index))
    raise "#{database} setup SQL failed:\n#{output}" unless status.success?

    @created << database
  end

  def drop_databases
    @created.each do |database|
      drop = if database == 'pg'
               "DROP DATABASE IF EXISTS grant_db;\nDROP USER IF EXISTS grant_user;\n"
             else
               "DROP DATABASE IF EXISTS grant_db;\nDROP USER IF EXISTS 'grant_user'@'127.0.0.1';\n"
             end
      output, status = Open3.capture2e(*database_command(database), stdin_data: drop)
      puts "Could not drop the #{database} database:\n#{output}" unless status.success?
    end
  end

  def database_command(database)
    ENV.fetch(database == 'pg' ? 'INSTALL_PAGES_PSQL' : 'INSTALL_PAGES_MYSQL').split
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
