# A program of its own, as an app has it: its main file asks, then starts a
# server that stays there, so the end of the main file is never reached.
#
#     server ENGINE DATABASE_FILE
#
# It prints one line for each question of its main file, then the port. It
# answers a request for /CALL/ASSOCIATION.
require "http/server"
require "../../../src/grant/drivers/sqlite3/sqlite3"
require "../../../src/grant"
require "../../../src/adapter/sqlite"
require "../../../src/adapter/sqlite/grant_engine"

Grant.settings.sqlite_engine = ARGV[0] == "grant" ? :grant : :libsqlite3
Grant::Connections << Grant::Adapter::Sqlite.new(name: "sqlite", url: "sqlite3:#{ARGV[1]}")

require "../association_scope_moments"

AssociationScopeMoments.prepare
AssociationScopeMoments.each { |call, association| puts AssociationScopeMoments.ask(call, association) }

server = HTTP::Server.new do |context|
  AssociationScopeMoments.each do |call, association|
    next unless context.request.path == "/#{call}/#{association}"
    context.response.print AssociationScopeMoments.ask(call, association)
  end
end
puts server.bind_tcp("127.0.0.1", 0).port
STDOUT.flush
server.listen
puts "the main file came to its end"
