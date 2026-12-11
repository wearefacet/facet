# F09-N3 — Drain window answers `409 Concurrent write` on read-only requests

- **Severity:** low (white)
- **Class:** misleading error class
- **Area:** backend — `src/http/responders.cr`, `src/http/json_error_handler.cr`
- **Status:** FIXED (2026-12-11) — connection-closure SQLSTATEs (class 08, 57P01) can never classify as the write conflict; they and pool retry exhaustion answer 503 naming `postgresql`. Triage: the observed GET 409s are a genuine 23505 race — parallel lazy schema migrations (`SELECT … FOR UPDATE` in autocommit) each compute `idx = MAX(idx)+1` and the loser hits the index. That locking defect is separate and still open.

## Finding

During graceful shutdown, in-flight `GET /Api/crm/Company` calls answered `409 Concurrent write on this document — retry the request` (6 occurrences, WARN on `facet.http`). A read cannot be a write conflict. The `Responders.mutation_write_conflict?` heuristic (SQLSTATE 23505 on `idx_mutations_doc_id_idx`) fires on pool-teardown errors during drain. The error class misleads; the retry advice happens to be harmless.

## Observed vs expected

- Observed (F09 sweep): stack with `stack/f09-main-persist.override.yml`; ~60 parallel `GET /Api/crm/Company?items=2` (Bearer + X-Requested-With); `docker compose restart backend` mid-burst → mix of 200, 503 (drain), and 409s. Six WARN lines: `GET … → 409 Concurrent write`.
- Expected: a read-only request never answers a write-conflict 409. During drain, an honest 503.

## Source confirmation

- `src/http/responders.cr:64-68` — `mutation_write_conflict?` matches SQLSTATE `23505` with constraint name `idx_mutations_doc_id_idx` and nothing else. No drain awareness; no connection-closure classes (08xxx, 57P01) in the rule.
- `src/http/json_error_handler.cr:104-110` — the handler maps a positive check to `409` with `MUTATION_CONFLICT_MESSAGE` ("Concurrent write on this document — retry the request") and one WARN on `facet.http`. This is the exact observed log shape.
- The message contract assumes the losing write never landed (`src/http/json_error_handler.cr:61-65`). A GET is not a writer, so the contract cannot hold for these hits.

## Triage note (the open point)

For the 409 to fire, the drain must surface a real 23505 on `idx_mutations_doc_id_idx` from a GET path. How a read reaches that SQLSTATE during pool teardown is not derivable statically. Candidates: a pooled connection torn down mid-statement and reused mid-transaction, or shutdown racing the request fiber's connection. Confirm against the F09 logs (the WARN lines carry the path and the SQLSTATE context) before the fix.

## Fix direction (not implemented)

Do not map connection-closure or pool-closed SQLSTATEs (08xxx, 57P01) to the write-conflict rule. During drain, answer 503 with the dependency named — the honest class for a shutting-down instance.

## Evidence

- F09 sweep logs: `facet.http` WARN lines `GET /Api/crm/Company → 409 Concurrent write on this document — retry the request` (6 occurrences during the restart burst).
