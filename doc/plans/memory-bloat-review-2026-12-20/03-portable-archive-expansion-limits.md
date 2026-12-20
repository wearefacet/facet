# MB-03 — Cap portable archive expansion and metadata reads

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/domain/portable/archive/reader.cr:95-106` extracts a tarball with `run_tar`.
  The path has no expanded-byte or entry-count accounting.
- `src/domain/portable/archive/reader.cr:118-149` copies every non-document zip entry with `IO.copy`.
  The loop has no expanded-byte or entry-count cap.
- `src/domain/portable/archive/reader.cr:109-117` already validates entry names.
  It also keeps document rows in the random-access document source.
- `src/domain/portable/archive/reader.cr:221-227` reads `bundle.yml` with `File.read`.
- `src/domain/portable/archive/reader.cr:316-360` reads YAML with `gets_to_end`.
  It reads legacy JSON with `File.read` or builds a complete JSON tree.

## Memory risk
- A compressed archive can expand without a portable-reader byte budget.
- Many small entries can consume resources without approaching a byte cap.
- One metadata entry can allocate a full string and object tree.
- Tar extraction can also fill the scratch disk before parsing starts.

## Fix plan
1. Add configured expanded-byte and entry-count limits to the portable reader.
2. Apply one shared byte budget across each tar or zip extraction.
3. Count entries before writing them. Stop at either limit with `Archive::Error`.
4. Read metadata through bounded streaming parsers. Add a per-metadata-file byte cap.
5. Preserve safe-name checks, document random access, and scratch cleanup in `ensure`.

## Acceptance tests
- Zip and tar inputs over the expanded-byte cap are refused.
- Archives over the entry-count cap are refused before unlimited extraction.
- Oversized YAML and JSON metadata are refused with the entry path.
- Valid archives at both limits retain their current import result.
- Path traversal attempts remain refused.
- Every failure removes the scratch directory and closes archive handles.
