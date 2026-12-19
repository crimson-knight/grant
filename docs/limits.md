# Limits

Every public input limit in Grant: each size, length, count, range and allowed set of values,
with the spec that proves it. Each limit is accepted at its edges, refused one step outside them, and
refused with the expected error (or the documented fallback). New limits add a row here in the same
pull request as their boundary spec.

## SQLite engine: storage layer (header, records, pages, pager, WAL, journal, files)

Every public input limit of the storage layer of Grant's SQLite engine
(`src/grant/sqlite_engine/*.cr`, without `sql/` and `query/`): the pager,
the page table, b-tree pages, record encoding and decoding, the database
header, the WAL and its wal-index, the rollback journal, the shared memory,
the file systems, the pointer map, and the constants of `limits.cr`. Each
row names the spec that proves it at both edges and one step past them.
Source lines are those of the commit that adds the row.

| Area | Input | Accepted range | Outside edge → result | Source (file:line) | Spec (file + `describe`/`it` name) |
|---|---|---|---|---|---|
| Database header | `DatabaseHeader.parse` byte count | at least 100 | 99 → `CorruptDatabase` /file is shorter than the 100-byte header/ | database_header.cr:40 | database_header_limits_spec.cr `.parse` "decodes the header" / "raises CorruptDatabase" |
| Database header | page size field (offset 16) | 512 to 32,768 as powers of two, and 1 meaning 65,536 | 511, 256, 0, 2, 32,769, 65,535 → `CorruptDatabase` /page size N is not a power of two from 512 to 65536/ | database_header.cr:54-58 | database_header_limits_spec.cr `.page_size_from` (four contexts) |
| Database header | read format version (offset 19) | 1 and 2 | 0, 3 → `CorruptDatabase` /read format version N is not 1 or 2/ | database_header.cr:76 | database_header_limits_spec.cr `.parse` "takes read format versions 1 and 2 and refuses 0 and 3" |
| Database header | payload fractions (offsets 21 to 23) | exactly 64, 32, 32 | 63/65, 31/33, 31/33 → `CorruptDatabase` /payload fractions are not 64, 32, 32/ | database_header.cr:82-83 | database_header_limits_spec.cr `.parse` "takes only the payload fractions 64, 32 and 32, refusing one step either side of each" |
| Database header | usable size (page size minus reserved bytes, offset 20) | at least 480 (`Limits::MIN_USABLE_SIZE`); 255 reserved on a 65,536-byte page | 479 (512-byte page, 33 reserved) → `CorruptDatabase` /usable page size 479 is below 480/ | database_header.cr:85-86 | database_header_limits_spec.cr `.parse` "at the lower edge of the usable size" / "one step outside the usable size" / "at the upper edge of the reserved bytes" |
| Database header | text encoding (offset 56) | 0 (read as UTF-8) to 3 | 4, 0xffffffff → `CorruptDatabase` /text encoding N is not 1, 2 or 3/ | database_header.cr:96-101 | database_header_limits_spec.cr `.parse` "takes text encodings 0 (read as UTF-8) to 3 and refuses 4 and 0xffffffff" |
| Pager | file length at open | at least one page | page size - 1 → `CorruptDatabase` /file is shorter than one page/; 99 → /file is shorter than the 100-byte header/ | pager.cr:1626-1634 | database_header_limits_spec.cr `Pager .new` "opens it" / "raises CorruptDatabase" |
| Pager | header page count (offset 28), when trusted | at most the pages in the file | one more → `CorruptDatabase` /header says 2 pages but the file holds 1/ | pager.cr:1657-1660 | database_header_limits_spec.cr `Pager .new` "takes the header's count" / "raises CorruptDatabase" |
| Pager | `Pager.open_read_write` (and `Database.open(read_write: true)`) `page_size:` | 512 to 65,536, powers of two | 256, 511, 513, 131,072 → `ArgumentError` /page_size N is not a power of two from 512 to 65536/ | pager.cr:243-244 | database_header_limits_spec.cr `.open_read_write` "takes page sizes 512 and 65,536 for a new database" / "refuses 256, 511, 513 and 131,072 with ArgumentError" |
| Pager | `Pager#request_page_size` (PRAGMA page_size) | 512 to 65,536, powers of two, before the first page | 256, 513, 131,072 → ignored (4,096 kept) | pager.cr:343-347 | already proven: empty_file_header_spec.cr `#request_page_size` "takes 512 and 65,536 on both engines" / "ignores each, keeping 4,096, on both engines" |
| Varint | `Varint.size` / `Varint.encode` value | 0 to 0x7f in 1 byte … up to 2^56 - 1 in 8 bytes | 0x80 → 2 bytes; 2^56 and every negative value → 9 bytes (the nine-byte cap, `Limits::MAX_VARINT_BYTES`) | varint.cr:66-98 | record_limits_spec.cr `Varint .size` "takes one byte up to 0x7f and two from 0x80" / "takes eight bytes up to 2^56 - 1 and nine from 2^56, and for every negative value"; `.encode` "writes each width edge so that .decode reads the value back in the same bytes" |
| Varint | `Varint.decode` *limit* | a varint that ends before *limit* | one that runs past it → `{0, 0}` | varint.cr:10-59 | already proven: unit_spec.cr `Varint .decode` "reads one to nine byte varints" / "returns a length of 0 for a varint that runs past the limit" |
| Record | columns in a record header (`Record::MAX_RECORD_COLUMNS`) | up to 32,767 | 32,768 → `CorruptDatabase` /record has more than 32767 columns/ | record.cr:7, 30 | record_limits_spec.cr `Record .decode` "decodes every column" / "raises CorruptDatabase" |
| Record | header size varint | from the varint's own length to the payload size | 0 and payload size + 1 → `CorruptDatabase` /record header size N is outside L..S/ | record.cr:17-18 | record_limits_spec.cr `.decode` "takes a header size from the varint's own length to the payload size, and refuses one byte either side" |
| Record | serial type | 0 to 9 and 12 up | 10, 11 → `CorruptDatabase` /serial type N is reserved/; -1 → /serial type -1 is negative/ | record.cr:43-56 | record_limits_spec.cr `.decode` "takes serial types 0 to 9 and 12 and up, and refuses 10, 11 and negative ones" |
| Record encoder | integer value → serial type | 1 byte for -128..127, 2 for -32,768..32,767, 3 for ±2^23, 4 for ±2^31, 6 bytes (type 5) for ±2^47 | one step past each → the next width; past 2^47 - 1 → 8 bytes (type 6) | record_encoder.cr:219-227 | record_limits_spec.cr `.integer_serial_type` "takes the fewest bytes at each width's edges and one more one step past them, for both signs" |
| Record encoder | `schema_format` for the values 0 and 1 | 4 and up → serial types 8 and 9 (no body) | 3 → serial type 1 | record_encoder.cr:220 | record_limits_spec.cr `.integer_serial_type` "stores 0 and 1 in the header alone from schema format 4, and in one byte before it" |
| Record encoder | whole record size (`Limits::MAX_RECORD_BYTES`) | up to 1,000,000,000 bytes | 1,000,000,001 → `LimitExceeded` /SQLITE_MAX_LENGTH exceeded: a record of 1000000001 bytes is larger than 1000000000/ (`limit` "SQLITE_MAX_LENGTH") | record_encoder.cr:171-174 | record_limits_spec.cr `.encode` "builds it" / "raises LimitExceeded naming SQLITE_MAX_LENGTH" |
| Stored value | REAL affinity on an integer (`SIX_BYTE_INTEGER_MAXIMUM`) | -2^47 to 2^47 - 1 stays INTEGER | one step past either end → REAL | record_encoder.cr:93-99 | record_limits_spec.cr `StoredValue .real` "keeps an integer inside the six-byte range and makes a REAL of one step past either end" |
| Stored value | whole REAL → INTEGER (`TWO_TO_THE_63`) | strictly between -2^63 and 2^63 | ±2^63 → kept as REAL | record_encoder.cr:102-106 | record_limits_spec.cr `.whole_number` "makes an INTEGER of a whole REAL inside -2^63 to 2^63, exclusive, and keeps the REAL at either end" |
