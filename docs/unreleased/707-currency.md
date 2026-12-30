- #NUMBER2: Money writes now store the amount and its currency together on
  all databases for columns with up to 18 digits. Use Grant::Money for bulk
  writes and direct column assignments, or nil to clear both columns.
  A Money delta must use the balance currency. A replacement may change it.
  Data owners must check earlier rows for missing or stale currency codes.
