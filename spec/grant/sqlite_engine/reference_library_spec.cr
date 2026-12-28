require "spec"
require "file_utils"
require "../../support/sqlite_engine/reference_library"

# SQLiteEngineReferenceLibrary.shell_in, which finds the pinned C SQLite
# 3.55.0 shell scripts/build_reference_sqlite.sh builds (#280), over stub
# shells that print a release and source id.
module ReferenceShellFixture
  PINNED = "3.55.0 #{SQLiteEngineReferenceLibrary::SOURCE_ID} (64-bit)"
  # The same release with another source id, as a vendor's own build prints.
  APPLE = "3.55.0 2025-06-12 13:14:41 f0ca7bba1c5e232e5d279fad6338121ab55af0c8c68c84cdfb18ba5114dcaapl (64-bit)"

  # Yields a new directory, removed afterwards. The stubs are POSIX shell
  # scripts, so the example is pending on Windows.
  def self.with_directory(& : String ->) : Nil
    {% if flag?(:windows) %}
      pending!("the stub shells are POSIX shell scripts")
    {% end %}
    directory = File.tempname("reference-shell")
    Dir.mkdir_p(directory)
    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # A directory under *root* named *name* whose `sqlite3` prints *version*.
  def self.stub(root : String, name : String, version : String) : String
    directory = File.join(root, name)
    Dir.mkdir_p(directory)
    path = File.join(directory, "sqlite3")
    File.write(path, "#!/bin/sh\necho '#{version}'\n")
    File.chmod(path, 0o755)
    directory
  end

  def self.path(*list : String) : String
    list.join(Process::PATH_DELIMITER)
  end
end

describe SQLiteEngineReferenceLibrary do
  describe ".shell_in" do
    it "finds the pinned shell listed after one that reports another source id" do
      ReferenceShellFixture.with_directory do |root|
        apple = ReferenceShellFixture.stub(root, "apple", ReferenceShellFixture::APPLE)
        pinned = ReferenceShellFixture.stub(root, "pinned", ReferenceShellFixture::PINNED)
        SQLiteEngineReferenceLibrary.shell_in(ReferenceShellFixture.path(apple, pinned)).should eq(File.join(pinned, "sqlite3"))
      end
    end

    context "at the boundary: a directory named sqlite3 before the pinned shell" do
      it "passes over it and finds the pinned shell" do
        ReferenceShellFixture.with_directory do |root|
          Dir.mkdir_p(File.join(root, "holder", "sqlite3"))
          pinned = ReferenceShellFixture.stub(root, "pinned", ReferenceShellFixture::PINNED)
          SQLiteEngineReferenceLibrary.shell_in(ReferenceShellFixture.path(File.join(root, "holder"), pinned)).should eq(File.join(pinned, "sqlite3"))
        end
      end
    end

    context "just past the boundary: only a shell of the same release with another source id, and an empty entry" do
      it "is nil" do
        ReferenceShellFixture.with_directory do |root|
          apple = ReferenceShellFixture.stub(root, "apple", ReferenceShellFixture::APPLE)
          SQLiteEngineReferenceLibrary.shell_in(ReferenceShellFixture.path("", apple, File.join(root, "missing"))).should be_nil
          SQLiteEngineReferenceLibrary.shell_in("").should_not be_a(String)
        end
      end
    end
  end
end
