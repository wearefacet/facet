# MB-04 — Stream package contents instead of retaining the envelope

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/package/config.cr:32-35` sets `packages.max_bytes` to 262,144,000 bytes, or 250 MiB.
- `src/package/archive.cr:53-59` sets the expanded-size factor to 10 times the upload cap.
- `src/package/archive.cr:144-163` enforces that expanded-byte cap while extracting zip entries.
  The entry loop has no entry-count cap.
- `src/package/archive.cr:73-99` stores every app `dist` file as `Bytes` and every seed row in `Envelope`.
- `src/package/archive.cr:123-136` reads the README and all package sections before building that envelope.
- `src/package/archive.cr:303-351` reads all app dist files and appends all seed entries.

## Memory risk
- One package retains all app bytes and seed document trees at the same time.
- The 250 MiB upload cap and 10x expansion cap do not bound object overhead.
- Many small entries can grow arrays, hashes, and path strings without a count limit.

## Fix plan
1. Keep the existing upload cap, expanded-byte cap, checksum verification, and name checks.
2. Add an archive entry-count limit and per-metadata-file limits.
3. Make app dist files path-backed or stream them directly to the installer.
4. Expose seed rows through an iterator instead of retaining `Array(DocumentEntry)` values.
5. Read the README and other metadata through bounded inputs.

## Acceptance tests
- A package with many dist files and seed rows keeps bounded live document objects.
- The existing expanded-byte cap still refuses an over-cap package.
- An over-entry-count package is refused before full materialization.
- Checksum, duplicate-name, and path-safety failures keep their current behavior.
- Installation produces the same files, seed documents, and README content.
