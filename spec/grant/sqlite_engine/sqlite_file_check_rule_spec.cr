require "spec"

# Enforces the rule of spec/support/sqlite_engine/file_check.cr: a spec file
# of the SQLite engine in which two connections or two programs use one
# database file ends with C SQLite reading the whole file back.
private module SQLiteFileCheckRule
  SPEC_FOLDER     = File.expand_path("..", __DIR__)
  LIST_OF_FOLDERS = ["sqlite_engine", "drivers/sqlite3"]

  # A `sqlite3` or helper process beside the engine, or an example that names
  # a second connection or program.
  SHARES_A_FILE = /SQLiteEngineShell\.new\(|Process\.new\(|\b(?:it|context|describe) "[^"]*\b(?:another|other|second|two|three|four|several) (?:connection|process|program)/

  def self.leaves_out_the_check?(source : String) : Bool
    source.matches?(SHARES_A_FILE) && !source.includes?("SQLiteFileCheck.expect_sound(")
  end

  def self.list_of_files : Array(String)
    LIST_OF_FOLDERS.flat_map { |folder| Dir.glob("#{SPEC_FOLDER}/#{folder}/**/*_spec.cr".gsub('\\', '/')) }
  end
end

describe "The SQLite file check" do
  it "ends every spec file in which connections or programs share a database file" do
    list_of_files = SQLiteFileCheckRule.list_of_files
    list_of_files.size.should be > 50
    list_of_files.select { |file| SQLiteFileCheckRule.leaves_out_the_check?(File.read(file)) }.should be_empty
  end

  it "finds a file that leaves it out, and passes one that has it" do
    sharing = "it \"keeps the row while another " + "connection reads\" do\nend"
    SQLiteFileCheckRule.leaves_out_the_check?(sharing).should be_true
    SQLiteFileCheckRule.leaves_out_the_check?("shell = SQLiteEngineShell" + ".new(path)").should be_true
    SQLiteFileCheckRule.leaves_out_the_check?("#{sharing}\nSQLiteFileCheck.expect_sound(path, {1})").should be_false
    SQLiteFileCheckRule.leaves_out_the_check?("it \"reads a row\" do\nend").should be_false
  end
end
