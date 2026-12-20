# MB-23 — Make MCP truncation cursors resume at the first omitted row

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/agent_tools/caps.cr:40-55` removes rows from the end of the current page until the payload fits. It keeps a prefix of that page.
- `src/agent_tools/caps.cr:70-78` sets `next_cursor` to `page + 1`, regardless of how many rows were removed.
- `src/util/pagination.cr:20-24` calculates the next offset from page and page size. `src/document/list.cr:218-220` uses that offset for the next query.
- `src/agent_tools/read.cr:750-770` also uses `page + 1` for its initial truncation metadata.

## Memory risk
Byte truncation can make the response smaller while making the cursor wrong. For example, page 2 with 100 rows keeps 40 rows. Cursor 3 starts at offset 200 and skips rows 41 through 100 of page 2. Clients cannot retrieve those rows through the advertised continuation.

## Fix plan
- Change the truncation cursor to identify the first omitted row, not the next original page number.
- Encode the next offset as the original page offset plus the kept-row count. Accept that cursor on the next tool call.
- Use a sort-key plus ID keyset cursor if the list contract moves away from offsets.
- Set `next_cursor` to null when no rows were omitted.

## Acceptance tests
- A 100-row page truncated to 40 rows resumes at row 41.
- Walking all cursors returns every row once with no gaps or duplicates.
- First, middle, and final page truncations report the correct continuation.
- An exact-fit page does not emit a false truncation cursor.
- Invalid cursors return a tool validation error.
