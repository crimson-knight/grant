# Counts the balance calls of Grant's engine for the statements of count.c.
require "../src/grant/sqlite_engine"

module BalanceCount
  class_property nonroot = 0_u32
  class_property quick = 0_u32
  class_property deeper = 0_u32
end

module Grant::SQLiteEngine
  class BTreeWriter
    private def balance_nonroot(parent : BalancePage, parent_index : Int32, page : BalancePage, root : Bool, bulk : Bool) : Nil
      BalanceCount.nonroot += 1
      previous_def
    end

    private def balance_quick(parent : BalancePage, leaf : BalancePage) : Nil
      BalanceCount.quick += 1
      previous_def
    end

    private def balance_deeper(root : BalancePage) : BalancePage
      BalanceCount.deeper += 1
      previous_def
    end
  end
end

alias Value = Grant::SQLiteEngine::Value
alias Session = Grant::SQLiteEngine::Query::Session

def run(session : Session, sql : String) : Nil
  query = session.prepare(sql)
  while query.step
  end
end

def each(session : Session, sql : String, numbers : Range(Int64, Int64), add : Int64) : Nil
  query = session.prepare(sql)
  numbers.each do |number|
    query.reset
    query.bind(1, (number + add).as(Value))
    query.bind(2, "row #{number} with some text".as(Value)) if sql.includes?("?2")
    while query.step
    end
  end
end

unique = "CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER UNIQUE, b TEXT)"
plain = "CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER, b TEXT)"
insert = "INSERT INTO t VALUES (?1, ?1, ?2)"
[{"append, no index", plain, insert, 1_000_000_i64}, {"append, UNIQUE column", unique, insert, 1_000_000_i64},
 {"UPDATE of the UNIQUE column", unique, "UPDATE t SET a = a + 1000000 WHERE id = ?1", 0_i64},
 {"DELETE by rowid", unique, "DELETE FROM t WHERE id = ?1", 0_i64}].each_with_index do |(name, table, sql, add), number|
  path = "g#{number}.db"
  session = Session.new(Grant::SQLiteEngine::Database.open(path, read_write: true))
  run(session, table)
  run(session, "BEGIN")
  each(session, insert, 1_i64..6000_i64, 0_i64)
  run(session, "COMMIT")
  run(session, "BEGIN")
  each(session, sql, 1_i64..1000_i64, add)
  BalanceCount.nonroot = BalanceCount.quick = BalanceCount.deeper = 0_u32
  each(session, sql, 1001_i64..6000_i64, add)
  puts "Grant\t#{name}\tnonroot #{BalanceCount.nonroot}\tquick #{BalanceCount.quick}\tdeeper #{BalanceCount.deeper}"
  run(session, "COMMIT")
  session.database.close
end
