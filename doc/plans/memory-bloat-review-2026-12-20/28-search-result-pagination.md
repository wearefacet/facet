# MB-28 — Paginate capped search results

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- HTTP search accepts `q` but no result cursor at `src/search/routes.cr:28-31` and `src/search/routes.cr:56-70`.
- The caps are five rows per doctype and 25 overall at `src/search/query.cr:18-23`.
- Each branch applies its cap at `src/search/query.cr:286-295`.
- Both final statement shapes apply the overall cap at `src/search/query.cr:332-345` and `src/search/query.cr:392-440`.
- Agent search fixes every doctype read to page 1 at `src/agent_tools/read.cr:320-362`.
- App-wide search concatenates capped group results before its final merge at `src/search/query.cr:90-104`.

## Memory risk
- Branch, statement, and final response row materialization have caps. This is not an unbounded hit-row claim.
- The strict pagination defect makes later hits unreachable.
- The app-wide intermediate array can hold one capped result per database group.
- Doctype enumeration is a separate issue. `MB-21` owns that work.

## Fix plan
- Add a keyset cursor for `score DESC, domain, doc_type, id`.
- Apply the cursor after RBAC and composition-root filtering. Fetch `cap + 1` rows.
- Return `next_cursor` from both HTTP transports.
- Merge database groups with a bounded top-`cap + 1` structure.
- Give agent search a cursor that includes its doctype position. Remove the fixed page 1 read.
- Leave readable-doctype enumeration redesign to `MB-21`.

## Acceptance tests
- Create six hits in one doctype and 26 overall. Assert continuation past both caps.
- Assert equal scores use the full tie-break order without duplicates.
- Assert denied roots do not consume a returned position or leak a hit.
- Assert many database groups do not build an unbounded intermediate hit array.
- Assert agent continuation reaches later doctypes after an earlier doctype fills the cap.
