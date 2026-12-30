- #NUMBER2: Grant now keeps the amount and currency together for every Money
  column on all databases, including defaults, imports and upserts. Use
  Grant::Money for bulk writes and direct column assignments, or nil to clear
  a nullable value. A replacement may change a separate currency. An addition
  must match the balance, and a fixed currency always applies. Data owners
  must check earlier rows for missing or stale currency codes.
