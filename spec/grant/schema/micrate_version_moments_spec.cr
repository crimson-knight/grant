require "../../support/m03_fixture"

# micrate `scaffold` and amber_cli write 14-digit versions (YYYYMMDDHHMMSS);
# earlier amber_cli releases wrote 17 digits (YYYYMMDDHHMMSSmmm). One project
# can hold both (amberframework/micrate#82, crimson-knight/grant#213).

private SQL_ONE = "-- +micrate Up\nCREATE TABLE m03_sql_one (id INTEGER PRIMARY KEY);\n-- +micrate Down\nDROP TABLE m03_sql_one;\n"
private SQL_TWO = "-- +micrate Up\nCREATE TABLE m03_sql_two (id INTEGER PRIMARY KEY);\n-- +micrate Down\nDROP TABLE m03_sql_two;\n"

private OLDER_SEVENTEEN_DIGIT_FILE = "20220907021800909_create_sql_one.sql"
private NEWER_FOURTEEN_DIGIT_FILE  = "20220908195432_create_sql_two.sql"

private def write_migration_file(dir : String, file_name : String, text : String = SQL_ONE) : Nil
  File.write(File.join(dir, file_name), text)
end

private def micrate_context(dir : String) : Grant::Schema::MigrationContext
  Grant::Schema::MigrationContext.new(M03Fixture.adapter, paths: [dir], tracking: Grant::Schema::Tracking::Micrate, verbose: false)
end

# An existing project: the 17-digit migration ran first, then the newer
# 14-digit one. Yields the directory and a context over it.
private def with_seventeen_then_fourteen_applied(& : String, Grant::Schema::MigrationContext ->) : Nil
  M03Fixture.tmpdir do |dir|
    write_migration_file(dir, OLDER_SEVENTEEN_DIGIT_FILE)
    micrate_context(dir).migrate
    write_migration_file(dir, NEWER_FOURTEEN_DIGIT_FILE, SQL_TWO)
    context = micrate_context(dir)
    context.migrate
    yield dir, context
  end
end

describe Grant::Schema do
  describe ".version_with_milliseconds" do
    it "reads a 14-digit version as its second with 000 milliseconds" do
      Grant::Schema.version_with_milliseconds(20220906195432_i64).should eq 20220906195432000_i64
    end

    context "at the boundary: the smallest and largest 14-digit versions" do
      it "adds 000 milliseconds" do
        Grant::Schema.version_with_milliseconds(10_000_000_000_000_i64).should eq 10_000_000_000_000_000_i64
        Grant::Schema.version_with_milliseconds(99_999_999_999_999_i64).should eq 99_999_999_999_999_000_i64
      end
    end

    context "at the boundary: the smallest and largest 17-digit versions" do
      it "keeps the version as written" do
        Grant::Schema.version_with_milliseconds(10_000_000_000_000_000_i64).should eq 10_000_000_000_000_000_i64
        Grant::Schema.version_with_milliseconds(99_999_999_999_999_999_i64).should eq 99_999_999_999_999_999_i64
      end
    end

    context "just past the boundary: 13 and 15 digits, zero, and a negative value" do
      it "keeps the value as written" do
        Grant::Schema.version_with_milliseconds(9_999_999_999_999_i64).should_not eq 9_999_999_999_999_000_i64
        Grant::Schema.version_with_milliseconds(9_999_999_999_999_i64).should eq 9_999_999_999_999_i64
        Grant::Schema.version_with_milliseconds(100_000_000_000_000_i64).should_not eq 100_000_000_000_000_000_i64
        Grant::Schema.version_with_milliseconds(100_000_000_000_000_i64).should eq 100_000_000_000_000_i64
        Grant::Schema.version_with_milliseconds(0_i64).should eq 0_i64
        Grant::Schema.version_with_milliseconds(-2_022_090_619_543_i64).should eq -2_022_090_619_543_i64
      end
    end
  end

  describe ".latest_version" do
    it "is the 14-digit version when it names a later moment than the 17-digit one" do
      Grant::Schema.latest_version([20220907021800909_i64, 20220908195432_i64]).should eq 20220908195432_i64
    end

    context "at the boundary: a 17-digit version one millisecond after a 14-digit one" do
      it "is the 17-digit version" do
        Grant::Schema.latest_version([20220908195432_i64, 20220908195432001_i64]).should eq 20220908195432001_i64
      end
    end

    context "just past the boundary: a 17-digit version one millisecond before a 14-digit one" do
      it "is the 14-digit version" do
        latest = Grant::Schema.latest_version([20220908195432_i64, 20220908195431999_i64])
        latest.should_not eq 20220908195431999_i64
        latest.should eq 20220908195432_i64
      end
    end

    it "is 0 for no versions" do
      Grant::Schema.latest_version([] of Int64).should eq 0_i64
    end
  end
end

describe Grant::Schema::MigrationContext do
  before_each { M03Fixture.reset! }
  after_all { M03Fixture.reset! }

  describe "#migrations" do
    it "orders a 17-digit file before a later 14-digit file" do
      M03Fixture.tmpdir do |dir|
        write_migration_file(dir, NEWER_FOURTEEN_DIGIT_FILE, SQL_TWO)
        write_migration_file(dir, OLDER_SEVENTEEN_DIGIT_FILE)
        micrate_context(dir).migrations.map(&.version).should eq [20220907021800909_i64, 20220908195432_i64]
      end
    end

    context "at the boundary: the 17-digit version one millisecond after the 14-digit one" do
      it "reads both, the 14-digit version first" do
        M03Fixture.tmpdir do |dir|
          write_migration_file(dir, "20220906195432001_create_sql_two.sql", SQL_TWO)
          write_migration_file(dir, "20220906195432_create_sql_one.sql")
          micrate_context(dir).migrations.map(&.version).should eq [20220906195432_i64, 20220906195432001_i64]
        end
      end
    end

    context "just past the boundary: a 14-digit and a 17-digit version naming the same moment" do
      it "raises InvalidMigration naming both" do
        M03Fixture.tmpdir do |dir|
          write_migration_file(dir, "20220906195432_create_sql_one.sql")
          write_migration_file(dir, "20220906195432000_create_sql_two.sql", SQL_TWO)
          error = expect_raises(Grant::Schema::InvalidMigration) { micrate_context(dir).migrations }
          error.message.to_s.should contain "Migrations CreateSqlOne (20220906195432) and CreateSqlTwo (20220906195432000) name the same moment."
        end
      end
    end

    context "just past the boundary: versions of 13, 15, 16 and 18 digits" do
      it "raises InvalidMigration naming the file and the digit count" do
        ["2022090619543", "202209061954320", "2022090619543200", "202209061954320000"].each do |written_version|
          M03Fixture.tmpdir do |dir|
            write_migration_file(dir, "#{written_version}_create_sql_one.sql")
            error = expect_raises(Grant::Schema::InvalidMigration) { micrate_context(dir).migrations }
            error.message.to_s.should contain "#{written_version}_create_sql_one.sql: version #{written_version} has #{written_version.size} digits."
          end
        end
      end
    end
  end

  describe "#migrate" do
    it "runs both, oldest moment first, on an empty database" do
      M03Fixture.tmpdir do |dir|
        write_migration_file(dir, NEWER_FOURTEEN_DIGIT_FILE, SQL_TWO)
        write_migration_file(dir, OLDER_SEVENTEEN_DIGIT_FILE)
        micrate_context(dir).migrate.should eq [20220907021800909_i64, 20220908195432_i64]
      end
    end

    it "runs a 14-digit file written after a 17-digit version was applied" do
      with_seventeen_then_fourteen_applied do |_dir, context|
        context.applied_versions.should eq Set{20220907021800909_i64, 20220908195432_i64}
        M03Fixture.table?("m03_sql_two").should be_true
      end
    end

    context "at the boundary: down to the 17-digit version applied just before the 14-digit one" do
      it "rolls back only the 14-digit migration" do
        with_seventeen_then_fourteen_applied do |_dir, context|
          context.migrate(20220907021800909_i64).should eq [20220908195432_i64]
          M03Fixture.table?("m03_sql_one").should be_true
          M03Fixture.table?("m03_sql_two").should be_false
        end
      end
    end

    context "just past the boundary: a target one millisecond before the 17-digit version" do
      it "raises UnknownMigrationVersion and changes nothing" do
        with_seventeen_then_fourteen_applied do |_dir, context|
          expect_raises(Grant::Schema::UnknownMigrationVersion, "No migration with version number 20220907021800908") do
            context.migrate(20220907021800908_i64)
          end
          M03Fixture.table?("m03_sql_two").should be_true
        end
      end
    end
  end

  describe "#current_version" do
    it "is the 14-digit version applied after the 17-digit one" do
      with_seventeen_then_fourteen_applied do |_dir, context|
        context.current_version.should eq 20220908195432_i64
      end
    end

    context "at the boundary: a 17-digit version one millisecond after the 14-digit one" do
      it "is the 17-digit version" do
        M03Fixture.tmpdir do |dir|
          write_migration_file(dir, "20220906195432_create_sql_one.sql")
          write_migration_file(dir, "20220906195432001_create_sql_two.sql", SQL_TWO)
          context = micrate_context(dir)
          context.migrate
          context.current_version.should eq 20220906195432001_i64
        end
      end
    end

    context "just past the boundary: nothing applied" do
      it "is 0" do
        M03Fixture.tmpdir do |dir|
          write_migration_file(dir, OLDER_SEVENTEEN_DIGIT_FILE)
          version = micrate_context(dir).current_version
          version.should_not eq 20220907021800909_i64
          version.should eq 0_i64
        end
      end
    end
  end

  describe "#status" do
    it "lists the versions by the moment they name" do
      with_seventeen_then_fourteen_applied do |_dir, context|
        context.status.map(&.version).should eq [20220907021800909_i64, 20220908195432_i64]
      end
    end

    context "at the boundary: versions one millisecond apart" do
      it "lists the 14-digit version first" do
        M03Fixture.tmpdir do |dir|
          write_migration_file(dir, "20220906195432001_create_sql_two.sql", SQL_TWO)
          write_migration_file(dir, "20220906195432_create_sql_one.sql")
          micrate_context(dir).status.map(&.version).should eq [20220906195432_i64, 20220906195432001_i64]
        end
      end
    end

    context "just past the boundary: versions naming the same moment" do
      it "raises InvalidMigration" do
        M03Fixture.tmpdir do |dir|
          write_migration_file(dir, "20220906195432_create_sql_one.sql")
          write_migration_file(dir, "20220906195432000_create_sql_two.sql", SQL_TWO)
          expect_raises(Grant::Schema::InvalidMigration, /name the same moment/) { micrate_context(dir).status }
        end
      end
    end
  end

  describe "#rollback" do
    it "rolls back the 14-digit migration applied after the 17-digit one" do
      with_seventeen_then_fourteen_applied do |_dir, context|
        context.rollback.should eq [20220908195432_i64]
        M03Fixture.table?("m03_sql_two").should be_false
        M03Fixture.table?("m03_sql_one").should be_true
        context.current_version.should eq 20220907021800909_i64
      end
    end

    context "at the boundary: two steps" do
      it "rolls back the 14-digit migration, then the 17-digit one" do
        with_seventeen_then_fourteen_applied do |_dir, context|
          context.rollback(2).should eq [20220908195432_i64, 20220907021800909_i64]
          context.current_version.should eq 0_i64
        end
      end
    end

    context "just past the boundary: the newest applied version's file is gone" do
      it "raises UnknownMigrationVersion for the 14-digit version, not the older 17-digit one" do
        with_seventeen_then_fourteen_applied do |dir, _context|
          File.delete(File.join(dir, NEWER_FOURTEEN_DIGIT_FILE))
          expect_raises(Grant::Schema::UnknownMigrationVersion, "No migration with version number 20220908195432") do
            micrate_context(dir).rollback
          end
          M03Fixture.table?("m03_sql_one").should be_true
        end
      end
    end
  end

  describe "#redo" do
    it "redoes the 14-digit migration applied after the 17-digit one" do
      with_seventeen_then_fourteen_applied do |_dir, context|
        context.redo.should eq [20220908195432_i64, 20220908195432_i64]
        M03Fixture.table?("m03_sql_two").should be_true
        context.current_version.should eq 20220908195432_i64
      end
    end

    context "at the boundary: two steps" do
      it "rolls back both, newest moment first, and runs them again oldest first" do
        with_seventeen_then_fourteen_applied do |_dir, context|
          context.redo(2).should eq [20220908195432_i64, 20220907021800909_i64, 20220907021800909_i64, 20220908195432_i64]
        end
      end
    end

    context "just past the boundary: the newest applied version's file is gone" do
      it "raises UnknownMigrationVersion for the 14-digit version" do
        with_seventeen_then_fourteen_applied do |dir, _context|
          File.delete(File.join(dir, NEWER_FOURTEEN_DIGIT_FILE))
          expect_raises(Grant::Schema::UnknownMigrationVersion, "No migration with version number 20220908195432") do
            micrate_context(dir).redo
          end
          M03Fixture.table?("m03_sql_one").should be_true
        end
      end
    end
  end
end

describe Grant::Schema::SkewReport do
  describe "#behind" do
    it "names the target whose 17-digit version is older than another target's 14-digit one" do
      report = Grant::Schema::SkewReport.new({"primary" => 20220907021800909_i64, "analytics" => 20220908195432_i64})
      report.latest.should eq 20220908195432_i64
      report.behind.should eq ["primary"]
    end

    context "at the boundary: a 17-digit version one millisecond after a 14-digit one" do
      it "names the 14-digit target" do
        report = Grant::Schema::SkewReport.new({"primary" => 20220908195432001_i64, "analytics" => 20220908195432_i64})
        report.behind.should eq ["analytics"]
      end
    end

    context "just past the boundary: every target at the same version" do
      it "names none" do
        report = Grant::Schema::SkewReport.new({"primary" => 20220908195432_i64, "analytics" => 20220908195432_i64})
        report.behind.should_not contain "primary"
        report.behind.should be_empty
      end
    end
  end
end

describe Grant::Schema::Dumper do
  before_each { M03Fixture.reset! }
  after_all { M03Fixture.reset! }

  describe "#dump_structure" do
    it "writes Micrate's history rows oldest moment first, so Micrate reads the newest row as current" do
      next unless M03Fixture.adapter.sqlite?

      history = Grant::Schema::SchemaMigration.new(M03Fixture.adapter, Grant::Schema::Tracking::Micrate)
      history.record(20220908195432_i64)
      history.record(20220907021800909_i64)
      io = IO::Memory.new
      Grant::Schema::Dumper.dump_structure(M03Fixture.adapter, io, Grant::Schema::Tracking::Micrate)

      io.to_s.should contain "(version_id, is_applied) VALUES (20220907021800909, TRUE), (20220908195432, TRUE);"
    end

    context "at the boundary: versions one millisecond apart" do
      it "writes the 14-digit row first" do
        next unless M03Fixture.adapter.sqlite?

        history = Grant::Schema::SchemaMigration.new(M03Fixture.adapter, Grant::Schema::Tracking::Micrate)
        history.record(20220908195432001_i64)
        history.record(20220908195432_i64)
        io = IO::Memory.new
        Grant::Schema::Dumper.dump_structure(M03Fixture.adapter, io, Grant::Schema::Tracking::Micrate)

        io.to_s.should contain "VALUES (20220908195432, TRUE), (20220908195432001, TRUE);"
      end
    end

    context "just past the boundary: no applied versions" do
      it "writes no history rows" do
        next unless M03Fixture.adapter.sqlite?

        Grant::Schema::SchemaMigration.new(M03Fixture.adapter, Grant::Schema::Tracking::Micrate).create_table
        io = IO::Memory.new
        Grant::Schema::Dumper.dump_structure(M03Fixture.adapter, io, Grant::Schema::Tracking::Micrate)

        io.to_s.should_not contain "(version_id, is_applied) VALUES"
      end
    end
  end
end

private def recorded_micrate_versions : Array(Int64)
  M03Fixture.adapter.open do |db|
    db.query_all("SELECT version_id FROM micrate_db_version WHERE version_id <> 0 ORDER BY id", as: Int64)
  end
end

private def load_definition_with_known_versions(version : Int64, list_of_known_versions : Array(Int64)) : Array(Int64)
  body = ->(_statements : Grant::Schema::SchemaStatements) { nil }
  Grant::Schema::Loader.new(M03Fixture.adapter, tracking: Grant::Schema::Tracking::Micrate, known_versions: list_of_known_versions)
    .load_definition(Grant::Schema::Definition.new(version, "spec", body))
  recorded_micrate_versions
end

private def load_snapshot_with_known_versions(version : Int64, list_of_known_versions : Array(Int64)) : Array(Int64)
  snapshot = Grant::Schema::SchemaSnapshot.new(version, [] of String, {} of String => Array(String), [] of Grant::Schema::DumpedTable)
  Grant::Schema::Loader.new(M03Fixture.adapter, tracking: Grant::Schema::Tracking::Micrate, known_versions: list_of_known_versions)
    .load_snapshot(snapshot)
  recorded_micrate_versions
end

describe Grant::Schema::Loader do
  before_each { M03Fixture.reset! }
  after_all { M03Fixture.reset! }

  describe "#load_definition" do
    it "records the known versions up to the loaded one by moment, oldest first" do
      rows = load_definition_with_known_versions(20220907021800909_i64, [20220908195432_i64, 20220907021800909_i64, 20220906195432_i64])
      rows.should eq [20220906195432_i64, 20220907021800909_i64]
    end

    context "at the boundary: a known 17-digit version naming the loaded 14-digit version's moment plus one millisecond" do
      it "records the loaded version and leaves the later one out" do
        load_definition_with_known_versions(20220906195432_i64, [20220906195432_i64, 20220906195432001_i64]).should eq [20220906195432_i64]
      end
    end

    context "just past the boundary: a known version one millisecond before the loaded one" do
      it "records it before the loaded version" do
        rows = load_definition_with_known_versions(20220906195432_i64, [20220906195431999_i64, 20220906195432_i64])
        rows.should_not eq [20220906195432_i64]
        rows.should eq [20220906195431999_i64, 20220906195432_i64]
      end
    end
  end

  describe "#load_snapshot" do
    it "records the known versions up to the snapshot's by moment" do
      load_snapshot_with_known_versions(20220908195432_i64, [20220907021800909_i64, 20220908195432_i64, 20220909000000_i64])
        .should eq [20220907021800909_i64, 20220908195432_i64]
    end

    context "at the boundary: a known version naming the same second one millisecond later" do
      it "leaves it out" do
        load_snapshot_with_known_versions(20220908195432_i64, [20220908195432_i64, 20220908195432001_i64]).should eq [20220908195432_i64]
      end
    end

    context "just past the boundary: a known 17-digit version one millisecond earlier" do
      it "records it first" do
        rows = load_snapshot_with_known_versions(20220908195432_i64, [20220908195432_i64, 20220908195431999_i64])
        rows.should_not eq [20220908195432_i64]
        rows.should eq [20220908195431999_i64, 20220908195432_i64]
      end
    end
  end
end
