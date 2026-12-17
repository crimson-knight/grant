require "../../../src/grant/drivers/sqlite3/libsqlite3"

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

  @[Link("sqlite3")]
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
  # hexadecimal), and compiles in DEFAULT_CKPTFULLFSYNC, the default the
  # engine takes on macOS.
  def self.apple_build? : Bool
    source_id.ends_with?("apl") && compile_option?("DEFAULT_CKPTFULLFSYNC")
  end

  # The linked library's release and source id, for a pending example's
  # description.
  def self.linked_description : String
    "#{String.new(Grant::LibSQLite3.libversion)} #{source_id}"
  end

  # The pending description of a comparison that needs the reference build.
  def self.pending_reason(what : String) : String
    "#{what} needs C SQLite 3.51.0 as scripts/build_reference_sqlite.sh builds it (the linked libsqlite3 is #{linked_description})"
  end
end
