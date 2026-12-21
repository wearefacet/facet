# MB-15 — Add byte budgets to REST list materialization

**Severity:** Medium
**Status:** Held for user input; no implementation remains for this item.

**Held decision:** Define the REST cursor wire and request format, byte-budget keys and defaults, oversized-row behavior, and compatibility.

## Evidence
- `src/http/list_request.cr:29-30` caps HTTP list requests at 1000 rows. This is a row cap, not a byte cap.
- `src/document/list.cr:811-850` selects `content`, `links`, and `meta` and builds every projection before the route renders the response.
- `src/document/routes.cr:303-324` calls the service first. `src/http/responders.cr:634-648` applies `select` while mapping the already materialized rows.
- `src/audit/list.cr:638-675` reads full mutation `arguments`. `src/audit/list.cr:197-202` applies redaction after `read_page` returns the page.

## Memory risk
A page can contain few rows with very large JSONB values. The row cap does not bound their encoded size. Selection and redaction do not prevent the initial database and Crystal allocations. The cited list paths have no response-byte budget for this growth.

## Fix plan
- Add a shared REST response-byte budget during page materialization, not only after final serialization.
- Pass document `select` into the read path where safe. Redact each audit row before retaining it.
- Stop at the byte budget and return an explicit continuation cursor. Keep a final wire-size check as a backstop.
- Preserve the existing row caps and authorization checks.

## Acceptance tests
- Large JSONB rows stay within the byte budget even when the row cap is not reached.
- A document `select` request with large unselected values stays within the budget.
- Audit redaction removes invisible values before byte accounting and response rendering.
- A truncated page returns a cursor that retrieves the first omitted row without duplicates.
- A final response never exceeds the configured wire budget.
