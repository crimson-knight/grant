# The example of #401 for the page of 0.32.2: first the fault, then the way around, each on fresh files.
require "./src/grant"
require "./src/adapter/sqlite/grant_engine"

def make_files
  {"app.db", "shop.db"}.each { |name| {"", "-wal", "-shm", "-journal"}.each { |ending| File.delete?(name + ending) } }
  DB.open("sqlite3:app.db") do |app|
    app.exec "CREATE TABLE sold(id INTEGER)"
    app.exec "INSERT INTO sold VALUES (1), (2)"
  end
  DB.open("sqlite3:shop.db") do |shop|
    shop.exec "CREATE TABLE sold(id INTEGER)"
    shop.exec "INSERT INTO sold VALUES (3)"
    shop.exec "CREATE TABLE stock(id INTEGER)"
    shop.exec "INSERT INTO stock VALUES (1), (2), (3)"
    shop.exec "CREATE TABLE orders(id INTEGER)"
    shop.exec "CREATE TRIGGER clean AFTER INSERT ON orders BEGIN DELETE FROM stock WHERE id IN (SELECT id FROM sold); END"
  end
end

def stock_left
  DB.open("sqlite3:shop.db") { |shop| shop.query_all("SELECT id FROM stock ORDER BY id", as: Int64) }
end

make_files
DB.connect("sqlite3:app.db") do |app|
  app.exec "ATTACH 'shop.db' AS shop"
  app.exec "INSERT INTO shop.orders VALUES (1)"
end
puts "attached: stock left #{stock_left}"

make_files
DB.connect("sqlite3:app.db") do |app|
  app.exec "ATTACH 'shop.db' AS shop"
  app.query_all("SELECT id FROM shop.stock", as: Int64)
  # from the page:
  DB.open("sqlite3:shop.db") do |shop|
    shop.exec "INSERT INTO orders VALUES (1)"
  end
end
puts "own connection: stock left #{stock_left}"

make_files
DB.open("sqlite3:app.db") { |app| app.exec "ALTER TABLE sold RENAME TO app_sold" }
DB.connect("sqlite3:app.db") do |app|
  app.exec "ATTACH 'shop.db' AS shop"
  app.exec "INSERT INTO shop.orders VALUES (1)"
end
puts "other names: stock left #{stock_left}"
