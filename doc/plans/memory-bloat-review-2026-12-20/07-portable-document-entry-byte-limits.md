# MB-07 — Add byte limits to portable document entries

**Severity:** Medium
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/domain/portable/archive/document_source.cr:36-39` defines a writer shard size of 10,000 lines.
  The comment says the reader accepts shards of any size.
- `src/domain/portable/archive/document_source.cr:384-413` reads each JSONL line into a `String`.
  It then parses the complete line with no per-document byte cap.
- `src/domain/portable/archive/reader.cr:316-329` reads an archive YAML entry with `gets_to_end`.
- `src/domain/portable/archive/reader.cr:342-360` reads legacy JSON with `File.read` or a complete JSON parse.
  Neither legacy form has a per-entry byte cap.

## Memory risk
- One JSONL line can allocate an arbitrarily large string and JSON tree.
- One legacy YAML or JSON entry can do the same.
- The writer's shard-line constant does not protect readers from external input.
- A single entry can exhaust memory before row validation starts.

## Fix plan
1. Add a configurable hard byte limit for each portable document entry.
2. Wrap JSONL line reads and legacy entry reads in a counting limited `IO`.
3. Reject an over-limit entry with `Archive::Error` and its path and line number.
4. Keep shard iteration streaming. Do not read a whole shard into memory.
5. Coordinate this per-entry limit with the archive-wide budget in MB-03.

## Acceptance tests
- A JSONL line over the limit is refused before JSON tree construction.
- Legacy YAML and JSON entries over the limit are refused.
- An entry exactly at the limit retains its current behavior.
- Errors name the archive path and JSONL line number.
- Normal multi-shard imports still stream and preserve row order.
- A refused entry leaves no partial document writes.
