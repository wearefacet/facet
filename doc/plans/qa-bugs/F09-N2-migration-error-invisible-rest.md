# F09-N2 — meta.migration_error is invisible on the REST surface

- **Severity:** low
- **Class:** API visibility gap
- **Verdict:** INFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `src/http/responders.cr:251-294`, `src/http/responders.cr:575-588`, `src/document/routes.cr:344-374`, `src/http/rest_routes.cr:258-262`, `src/document/migrate.cr:192-245`, `src/document/list.cr:913-916`, `src/doctype/migration_retry.cr:40-41`, `src/doctype/migration_retry.cr:64-86`, `src/doctype/migration_retry_cli.cr:88-97`, `spec/http/meta_migration_error_spec.cr:43-79`

## Reported problem

⇄ Fault a doc mid-migration (see F09 run-notes recipe) → `GET /Api/<doc>` serves it as-stored; `meta` shows only `schema_version` — no migration-error marker. Discovery is psql or `doctype:migrate-retry --dry-run`. Expected: an API-visible marker (for example `meta.migration_error`) so agents and UI can surface stuck docs. Result claimed: the sticky marker plus the CLI retry flow is loud at the CLI but invisible over REST.

## Verification

- The marker rides the REST meta today. The response builder reads `meta.migration_error` from the projection and merges it into the response meta when set: "Surface the lazy-migration failure marker (B-342): a row that serves stale content because its migration failed must be discoverable through the API, not only in the `projections.meta` column" (`src/http/responders.cr:255-259,285-291`).
- Every single-document GET builds its meta through that builder: the flat route calls `HTTP::Helpers.document_meta` (`src/document/routes.cr:364-367`); nested child reads go through `write_result` → `write_document_result` → `document_meta` (`src/http/rest_routes.cr:258-262`; `src/http/responders.cr:323-336`).
- Lists carry it too: `projection_list` calls `document_meta` per row (`src/http/responders.cr:575-588`), and the REST list handler writes rows through `projection_list` (`src/http/rest_routes.cr:681-686`).
- A shipped spec pins all three surfaces and the healthy case (`spec/http/meta_migration_error_spec.cr:43-79`): the read meta carries the marker string, a list row meta carries it, and a healthy document's meta omits it.
- The write side is as the report assumes: a failed lazy migration persists the marker into `projections.meta` as a snapshot mutation (`src/document/read.cr:139-153`; `src/document/migrate.cr:202-233`; the list path writes it at `src/document/list.cr:913-916`).
- The kernel of truth: no list filter exists for "find the stuck docs". `Document::List` has no `migration_error` filter branch — its only reference is the marker write (`src/document/list.cr:913-916`) — so set-discovery over the API is not possible. psql or `facet doctype:migrate-retry --dry-run` counts the marked rows (`src/doctype/migration_retry.cr:69-86`; `src/doctype/migration_retry_cli.cr:88-97`; `doc/backend/cli.md:36,185-187`).
- Root cause of the confusion: a stale comment. `src/doctype/migration_retry.cr:40-41` still says "The marker stays invisible through REST reads and lists (B-342), so the CLI door is the recovery surface" — the same ticket the response builder cites for surfacing it. The comment predates the surfacing and was never updated.

## Veracity

The reported behaviour — `meta` shows only `schema_version` and no migration-error marker — is contradicted by the source and by a shipped spec: REST read and list responses carry `meta.migration_error` since B-342. The sub-claim that the API offers no filter to discover the stuck set holds. Verdict: INFIRMED, with one true residual gap (no discovery filter).

## How to repeat

1. ⇄ Fault a document mid-migration (the F09 run-notes recipe): register `schema_version 2` whose migration function raises, then GET the document once — the read path writes the marker (`src/document/read.cr:139-153`).
2. ⇄ `GET /Api/<domain>/<doctype>/<id>` → 200. `meta` carries `"migration_error": "<the failure message>"` beside `"schema_version"`.
3. ⇄ `GET /Api/<domain>/<doctype>` → the row's `meta` carries the same marker.
4. ⇄ `facet doctype:migrate-retry <domain.Doctype> --dry-run` → "N document(s) carry a migration_error marker."

## Fix options

1. Docs only: add one line to `doc/backend/schema-migration.md` → Error recovery, stating the marker rides `meta.migration_error` on REST read and list responses (present reality), and correct the stale sentence in `src/doctype/migration_retry.cr:40-41`. Trade-off: text-only; removes the misleading comment that likely produced this finding.
2. Add a list filter (for example `migration_error=true`) so agents and UI can enumerate stuck docs without psql. Trade-off: a bespoke filter for a rare failure tail; the CLI dry-run already counts; new query surface to maintain.
3. UI surfacing (a badge on stuck rows). Larger scope; worth it only if operators meet the state often.

**Recommendation:** Option 1 — the visibility the report asks for already exists; only the stale comment and the doc line need attention. Option 2 stays open if agents need API-only discovery.
