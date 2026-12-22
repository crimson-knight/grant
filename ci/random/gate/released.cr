# The release before the tested commit, as a judge of `OwnResult`'s faults: a row
# without its parent that it refused must stay refused. Built from that release's
# source in work/released, so it holds nothing of the tested commit.
#
#   released FILE [CHECK] < a JSON list of statements
#
# Runs the statements on FILE and prints, as JSON, each one's error and the
# lines its own foreign_key_check (or the query CHECK) gives after it, or null when that check fails
# (v0.32.1 finds no index for some keys that name their own table).
require "json"
require "../released/spec/support/sqlite_engine/write_oracle"

session = SQLiteWriteOracle::Pair.open_session(ARGV[0])
answers = Array(String).from_json(STDIN.gets_to_end).map do |sql|
  error = SQLiteQueryOracle.engine_query(session, sql).error
  check = SQLiteQueryOracle.engine_query(session, ARGV[1]? || "PRAGMA foreign_key_check")
  {error, check.error ? nil : check.list_of_rows.map(&.map { |value| value.nil? ? "NULL" : value.to_s }.join("|"))}
end
session.database.close
puts answers.to_json
