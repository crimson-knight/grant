# 0001. The SQLite engine's printf() and format() match C SQLite byte for byte, and refuse only the forms C keeps for itself

Date: 2026-12-17. Pull request: (this pull request). Issue: #235. Decided by Seth, 2026-12-17.

## What was chosen
`Grant::SQLiteEngine` implements `printf()` and `format()` as one function with two names (`src/grant/sqlite_engine/query/printf_function.cr`), ported from `sqlite3_str_vappendf` (printf.c) and `printfFunc` (func.c) of SQLite 3.51.0. It covers the conversions `%d %i %u %f %e %E %g %G %x %X %o %c %s %z %q %Q %w %%`, the flags `-`, `+`, space, `0`, `#` and `,`, the `l` and `ll` length flags (read and ignored, as C does for SQL arguments), and width and precision, fixed or from an argument (`*`).

C's limits are kept as C has them:

- A fixed width or precision keeps the low 31 bits of its digits, read with 32-bit wrapping, so `%4294967301d` has width 5 and `%2147483648d` has width 0.
- A `*` width or precision is the argument's integer cut to 32 bits. A negative width left-justifies, and a negative precision counts as positive. -2,147,483,648 means width 0 or the default precision.
- Float precision stops at 100,000,000 (SQLITE_FP_PRECISION_LIMIT).
- The result is NULL, not an error, when the text or one conversion's scratch buffer would pass SQLITE_LIMIT_LENGTH (1,000,000,000 bytes). C's string accumulator drops its text in that case and printfFunc returns that empty pointer as NULL.

The `!` flag and the conversions `%n`, `%p`, `%r`, `%T` and `%S` raise `Grant::SQLiteEngine::UnsupportedSQL`. The message names the function as called and the form: `unsupported SQL: printf() flag !`, `unsupported SQL: format() conversion %n`. The format is scanned as C's parser reads it, before any output. A literal format is scanned when the statement is prepared, the same timing as the error the engine raised before. Any other format (a column, a parameter) is scanned when the call runs.

A NaN never reaches printf, in C or in the engine: `sqlite3_bind_double` stores a NaN as NULL, and `PreparedQuery#bind` now does the same, so `printf('%f', ?)` bound to NaN gives `0.000000` as C does. C's `NaN` text is unreachable from SQL. The engine keeps the code for it, ported with the rest.

A refused form that C would reach refuses the whole call. One that follows a conversion where C stops (an unknown letter, as in `'%y%n'`) is never reached and does not refuse. The engine then returns what C returns.

## Why
Seth ruled on 2026-12-17 that the engine implements printf() and format() from the common cases through the rare ones, matching C byte for byte. Only the exceptionally rare pieces stay refused. A query that works on C SQLite raised "unsupported SQL: function printf()" on the engine before this change.

The refused forms either serve SQLite's own internal messages or depend on C's character handling rather than SQL values:

- `%T` and `%S` print parser tokens and FROM items. In a SQL call, C stops the output there.
- `%n` writes nothing.
- `%p` prints the argument as a hexadecimal pointer.
- `%r` prints an English ordinal.
- `!` switches several conversions to character counting and alternate float rounding (26 digits, trailing zeros removed).

Copying them would add code that no SQL user needs. Refusing the whole call, rather than formatting around the form, means the engine never returns a text that differs from C's.

## Evidence
`spec/grant/sqlite_engine/query/printf_spec.cr` compares the engine with the pinned C reference: 3.51.0 built by `scripts/build_reference_sqlite.sh` from the amalgamation with sha256 `1caf7116f2910600d04473ad69d37ec538fa62fa36adccd37b5e0e43647c98be`, matched by source id. The comparison covers:

- every implemented conversion with the flag, width and precision combinations;
- integers, reals, texts and blobs, including Int64::MIN and MAX, ±0.0, 5e-324, 1.7976931348623157e308, ±Infinity, a bound NaN, NULL, empty texts and zero bytes;
- the caps above, at and one step past each;
- 4,000 seeded random calls.

The spec fails on the parent commit, where every call raises. Each refused form has its own example asserting the exact message.

Two limits differ from C by allocator only:

- **Output at the length limit.** C rounds each accumulator allocation to the allocator's size: 8 bytes on the Linux reference build, malloc_size on macOS. The engine keeps the 8-byte rounding. So a text within one allocation quantum of 1,000,000,000 bytes is NULL on the engine and on the Linux reference, while the macOS build of the same source may return it.
- **The 1 GB cases are not in the spec.** The largest accepted outputs (for example `%.999999990d`) need about 1 GB per side. The NULL side of each limit is in the spec.

## Rejected
- Keep refusing printf() and format(): rejected by Seth's ruling. A common SQL function stays unusable on the engine.
- Implement the refused forms too: `%T` and `%S` have no SQL meaning, and `!` would roughly double the float and character code for a flag SQL users do not reach for.
- Format up to a refused form and return the partial text: the text would differ from C's without warning.
- Raise "string or blob too big" past the length limit: C returns NULL there, and the engine matches C.

## What would change it
A user report of a query that needs `!`, `%p` or `%r`. A SQLite release that changes printf.c: compare its printf.c with 3.51.0's and rerun the spec against the new reference.
