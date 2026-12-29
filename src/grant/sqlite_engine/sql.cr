# The SQL front end (milestone G3): SQLite's tokenizer and grammar in
# Crystal, producing a typed syntax tree and printing it back as SQL.
# Specification: https://www.sqlite.org/lang.html and SQLite's parse.y.
module Grant::SQLiteEngine::SQL
end

# These two and this folder are all the front end needs, so the C library path
# loads it without the rest of the engine.
require "./errors"
require "./limits"
require "./sql/token"
require "./sql/keywords"
require "./sql/limits"
require "./sql/parse_error"
require "./sql/tokenizer"
require "./sql/ast"
require "./sql/expression_children"
require "./sql/printer"
require "./sql/expression_parsing"
require "./sql/select_parsing"
require "./sql/table_parsing"
require "./sql/statement_parsing"
require "./sql/parser"
require "./sql/prepared_text"
require "./sql/savepoint_text"
