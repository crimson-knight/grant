# 0001. The SQLite engine's printf() and format() match C SQLite byte for byte, and refuse only the forms C keeps for itself

Date: 2026-12-17. Pull request: #248. Issue: #235. Decided by Seth, 2026-12-17.

## What was chosen
`Grant::SQLiteEngine` implements `printf()` and `format()` as one function with two names (`src/grant/sqlite_engine/query/printf_function.cr`), ported from `sqlite3_str_vappendf` (printf.c) and `printfFunc` (func.c) of SQLite 3.51.0. It covers the conversions `%d %i %u %f %e %E %g %G %x %X %o %c %s %z %q %Q %w %%`, the flags `-`, `+`, space, `0`, `#` and `,`, the `l` and `ll` length flags (read and ignored, as C does for SQL arguments), and width and precision, fixed or from an argument (`*`).

C's limits are kept as C has them:

- A fixed width or precision keeps the low 31 bits of its digits, read with 32-bit wrapping, so `%4294967301d` has width 5 and `%2147483648d` has width 0.
- A `*` width or precision is the argument's integer cut to 32 bits. A negative width left-justifies, and a negative precision counts as positive. -2,147,483,648 means width 0 or the default precision.
- Float precision stops at 100,000,000 (SQLITE_FP_PRECISION_LIMIT).
- The result is NULL, not an error, when growing the text or one conversion's scratch buffer would pass SQLITE_LIMIT_LENGTH (1,000,000,000 bytes). C's string accumulator drops its text in that case and printfFunc returns that empty pointer as NULL.
- A text of at most limit − 1 bytes is always returned; a text that reaches the limit through appends is decided by how much the allocator gave the accumulator, since an append that fits the allocation does not grow it. The engine models the Linux reference build on every platform: SQLite rounds each request to 8 bytes and records that size itself, so the answer is fixed. A text longer than the limit, which that rounding allows when the limit is not a multiple of 8, is refused as `sqlite3_result_text` refuses it: "string or blob too big" (SQLITE_TOOBIG).
- The macOS build of the same source asks malloc_size, whose answer depends on what the process freed before. The same call at a 33,554,432-byte limit, `printf('%s%s', a, b)` with two 16,777,216-byte texts, gave NULL in a fresh `sqlite3` shell and "string or blob too big" in the spec process after earlier large allocations (laptop, pinned build). So the macOS answer at the limit cannot be matched, and `printf('%999999998d%s', 1, 'abc')` is NULL on the engine and on the Linux reference, while macOS C may raise there.

The `!` flag and the conversions `%n`, `%p`, `%r`, `%T` and `%S` raise `Grant::SQLiteEngine::UnsupportedSQL`. The message names the function as called and the form: `unsupported SQL: printf() flag !`, `unsupported SQL: format() conversion %n`.

- **When the call runs:** the engine reads the format as C does and refuses when it reaches a refused form while the text is still whole.
  - A form after a conversion where C stops is never reached and does not refuse: an unknown letter (`'%y%n'`), or a scratch buffer past the limit (`'%.1000000000d%n'`). The engine returns what C returns there.
  - A form reached after the text was dropped at the limit gives NULL, as C's result is NULL whatever follows.
- **At prepare:** a literal format is checked, as the engine's earlier error was. A refused form is refused only when C reaches it whatever the arguments are. The check gives up, leaving the decision to the call, at the first conversion where C might stop or drop the text first: an unknown letter, a `*`, a text conversion, or numbers whose widths and precisions could add up to the limit.
- **The one difference left:** a refused form followed by a later step past the limit (`'%n%2147483647d'`). C formats past the form and then gives NULL. The engine has refused the call by then.

A NaN reaches printf in neither C nor the engine. `sqlite3_bind_double` and `sqlite3_result_double` store a NaN as NULL. `PreparedQuery#bind` now does the same, and so do `sum()`, `total()` and `avg()`, whose sum of +Inf and -Inf is NaN (#252, fixed here). `printf('%f', sum(x))` over +Inf and -Inf therefore gives `0.000000` in both. C's `NaN` text is unreachable from SQL. The engine keeps the code for it, ported with the rest.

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
- sum(), total() and avg() over +Inf and -Inf, through printf and typeof;
- a refused form after a step where C stops;
- 4,000 seeded random calls;
- the length limit's edges, under two lowered limits (C's `sqlite3_limit(SQLITE_LIMIT_LENGTH)` and the engine's `limit` argument): 33,554,432 bytes, a whole number of pages, and 33,554,532 bytes, which is neither a page nor an 8-byte multiple. Each step that grows the text is put just under, at and just past the limit: one append, a later append, reallocation of two halves, doubling over 64 appends, `%c`'s tail copy, and the integer, float and quoting scratch buffers.

The spec fails on the parent commit, where every call raises. Each refused form has its own example asserting the exact message.

The default limit's accepted edge (about 1 GB per side, for example `%.999999990d`) is not in the spec; the lowered limits test the same code at its edges. Calls whose answer the allocator decides are compared with C on Linux; elsewhere the spec checks the engine's answer against the 8-byte model.

## Rejected
- Keep refusing printf() and format(): rejected by Seth's ruling. A common SQL function stays unusable on the engine.
- Implement the refused forms too: `%T` and `%S` have no SQL meaning, and `!` would roughly double the float and character code for a flag SQL users do not reach for.
- Format up to a refused form and return the partial text: the text would differ from C's without warning.
- Raise "string or blob too big" whenever growing the text would pass the limit: C returns NULL there, and raises only for a finished text longer than the limit. The engine matches both.
- Modeling macOS malloc_size (page rounding past 8 MiB): it matched a fresh process but not one that had freed large blocks before, so it would trade a fixed answer for one that is still wrong part of the time.

## What would change it
A user report of a query that needs `!`, `%p` or `%r`. A SQLite release that changes printf.c: compare its printf.c with 3.51.0's and rerun the spec against the new reference.
