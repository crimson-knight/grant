require "../../../src/grant/drivers/sqlite3/libsqlite3"
require "./strict_reads"

# The C SQLite Grant's engine is checked against: 3.51.0, built with the
# amalgamation's own defaults from sqlite-amalgamation-3510000.zip, sha256
# 1caf7116f2910600d04473ad69d37ec538fa62fa36adccd37b5e0e43647c98be, which
# scripts/build_reference_sqlite.sh (macOS and Linux) and
# scripts/windows/build_sqlite.ps1 build. A comparison whose answer depends on
# the C library's release or build options runs only against it and is
# pending elsewhere.
#
# The release number alone does not name it: macOS ships a library that
# reports 3.51.0 but is a 2025-06-12 snapshot built with Apple's options
# (DEFAULT_CKPTFULLFSYNC, OMIT_LOAD_EXTENSION, MAX_PAGE_COUNT=1073741823,
# legacy_alter_table on), so the source id is compared as well.
module SQLiteEngineReferenceLibrary
  VERSION_NUMBER = 3_051_000
  SOURCE_ID      = "2025-11-04 19:38:17 fb2c931ae597f8d00a37574ff67aeed3eced4e5547f9120744ae4bfa8e74527b"

  # Grant::LibSQLite3 above already links the reference library. The
  # source-ID check and the database driver must use that same link.
  lib LibReference
    fun sourceid = sqlite3_sourceid : UInt8*
    fun compileoption_used = sqlite3_compileoption_used(name : UInt8*) : Int32
  end

  # Whether the linked library is the pinned reference build.
  def self.linked? : Bool
    linked_release? && source_id == SOURCE_ID
  end

  # Whether the linked library reports release 3.51.0, whoever built it.
  def self.linked_release? : Bool
    Grant::LibSQLite3.libversion_number == VERSION_NUMBER
  end

  def self.linked_on_macos? : Bool
    {% if flag?(:darwin) %}
      linked?
    {% else %}
      false
    {% end %}
  end

  def self.source_id : String
    String.new(LibReference.sourceid)
  end

  # Whether the linked library was compiled with *option*, named without its
  # `SQLITE_` prefix (sqlite3_compileoption_used).
  def self.compile_option?(option : String) : Bool
    LibReference.compileoption_used(option) == 1
  end

  # Whether the linked library is the one macOS ships. Apple ends the source
  # id's hash with "apl", which no upstream id can carry (its hash is
  # hexadecimal), and compiles in DEFAULT_CKPTFULLFSYNC. Its defaults are
  # not the engine's, which follows upstream's on every platform (#270).
  def self.apple_build? : Bool
    source_id.ends_with?("apl") && compile_option?("DEFAULT_CKPTFULLFSYNC")
  end

  # The linked library's release and source id, for a pending example's
  # description.
  def self.linked_description : String
    "#{String.new(Grant::LibSQLite3.libversion)} #{source_id}"
  end

  # The reference build's own `sqlite3` shell, which
  # scripts/build_reference_sqlite.sh (scripts/windows/build_sqlite.ps1 on
  # Windows) builds next to the library: the first CRYSTAL_LIBRARY_PATH
  # directory whose shell reports the pinned release and source id. Nil
  # when no such shell is there. A shell of another release reads a file
  # differently (3.53 renders a REAL as text with 17 digits instead of 15,
  # so an index on such a text holds entries it no longer computes, #280).
  def self.shell : String?
    return @@shell if @@shell_searched
    @@shell_searched = true
    @@shell = shell_in(ENV["CRYSTAL_LIBRARY_PATH"]? || "")
  end

  @@shell : String? = nil
  @@shell_searched = false

  # The first directory of *library_path* (a CRYSTAL_LIBRARY_PATH value)
  # holding a `sqlite3` file (`sqlite3.exe` on Windows) that runs and
  # reports the pinned release and source id; nil when none does. A
  # directory named `sqlite3`, or a file that is not executable, is passed
  # over.
  def self.shell_in(library_path : String) : String?
    name = {% if flag?(:windows) %} "sqlite3.exe" {% else %} "sqlite3" {% end %}
    wanted = "3.51.0 #{SOURCE_ID}"
    library_path.split(Process::PATH_DELIMITER).each do |directory|
      next if directory.empty?
      candidate = File.join(directory, name)
      next unless File.file?(candidate) && File::Info.executable?(candidate)
      output = IO::Memory.new
      Process.run(candidate, ["-version"], output: output, error: Process::Redirect::Close)
      return candidate if output.to_s.starts_with?(wanted)
    end
    nil
  end

  # The pending description of the sqlite3 shell's check of a file, without
  # the reference build's shell.
  def self.shell_pending_reason(what : String) : String
    "#{what} needs the sqlite3 shell of C SQLite 3.51.0 as scripts/build_reference_sqlite.sh builds it " \
    "(none on CRYSTAL_LIBRARY_PATH reports #{SOURCE_ID})"
  end

  # The pending description of a comparison that needs the reference build.
  def self.pending_reason(what : String) : String
    "#{what} needs C SQLite 3.51.0 as scripts/build_reference_sqlite.sh builds it (the linked libsqlite3 is #{linked_description})"
  end
end
