# F10-N6 — Grid undo of a pasted block sends a quoted int64, the PATCH fails, the block stays half-reverted

- **Severity:** high
- **Class:** silent-success (partial undo, data left half-reverted)
- **Verdict:** PARTIAL
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `frontend/src/lib/grid/Grid.svelte:1206-1342,1591-1687`, `frontend/src/lib/grid/writeQueue.ts:14-55,71-109,181-195`, `frontend/src/lib/grid/coerce.ts:120-175,310-376`, `frontend/src/lib/datasource/DocumentDataSource.ts:35-38,73-79,134-144`, `frontend/src/lib/datasource/losslessJson.ts:4-21,58-83`, `src/doctype/field_types/integer_type.cr:10-25`, `src/document/update.cr:615-628`

## Reported problem

Grid undo of a pasted block writes numeric fields back as strings, so the undo PATCH answers 422 and the row silently does not restore. Repro: on the grid surface over a doctype with int/money columns, paste a 2-row TSV block (`Pasted1⇥1,234.56⇥$ 85,000.00⏎Second⇥5⇥3.50`) over two rows, then ⌘Z. Row 1 restores (PATCH `{"f_string":"S-000","f_money":{…}}` → 200). Row 2's undo PATCH sends `{"f_string":"S-edge","f_int":"-9223372036854775",…}` — `f_int` quoted → 422 `invalid_type` ("must be an integer"), with no toast and no error frame; the row keeps the pasted values while the undo appears to have succeeded. Server-side check: row 1 restored, row 2 still held pasted values. The report guessed the paste-undo snapshot stores pre-paste values as display strings, and called the corruption paste-path-specific.

## Verification

The write and undo paths:

- Paste: `handlePaste` → `pasteBlock` (`Grid.svelte:1547-1554,1591-1687`). Each cell's text coerces through `coercePaste` into a typed value (`Grid.svelte:1633-1651`; `coerce.ts:310-376` — `integer` → a JS number, `money` → `{value: decimal string, currency}`). Each touched row sends one PATCH through `commitDiff`, all rows sharing one `action` id — the undo unit (`Grid.svelte:1605,1665`).
- The undo snapshot: `commitDiff` captures `before[key] = item[key]` from the row model — typed model values, not display text (`Grid.svelte:1221-1237`). The queue records `{rowId, before, after, action}` once the PATCH resolves (`writeQueue.ts:86-97`).
- The undo: `undo()` builds `revert[key] = entry.before[key]` and writes it back without an action token (`Grid.svelte:1321-1342`). So the undo PATCH re-sends the row model's pre-paste values verbatim.

Where the quoted string actually comes from — the report's root-cause guess is wrong:

- `DocumentDataSource` parses every API response through `parseLosslessJson`, which quotes integer literals past `Number.MAX_SAFE_INTEGER` (9007199254740991) so they arrive as exact decimal strings (`DocumentDataSource.ts:73-79`; `losslessJson.ts:4-21,58-83`; the spec pins this: `losslessJson.spec.ts:17-35`). `-9223372036854775` is past the safe range, so the row model holds the string `"-9223372036854775"` — before any paste, snapshot, or undo exists. The paste snapshot stores that model value faithfully; it does not stringify anything.
- The PATCH body is `JSON.stringify(diff)` (`DocumentDataSource.ts:134-144`), so the model string goes on the wire quoted: `"f_int":"-9223372036854775"`.
- The backend refuses it correctly per the wire contract: `IntegerType#validate` requires a JSON number — `as_i64?` on a string is nil → `ValidationError` "must be an integer", code `invalid_type` (`src/doctype/field_types/integer_type.cr:10-25`), surfaced as `422 "Document validation failed"` with details (`src/document/update.cr:615-628`).

Failure visibility:

- "No toast" holds: the only toast in the write-failure path is the 403 branch (`Grid.svelte:1257-1265`); a 422 raises none. `undo()` toasts only when a cell's current value drifted from the recorded `after` (`Grid.svelte:1333-1341`) — not the case here.
- "No error frame" does not match the code: on a non-403 failure `commitDiff` sets per-cell error frames on every written cell — the offending key gets the 422's own message from `details`, its siblings a generic fallback (`Grid.svelte:1266-1289`), and the frames render as a red inset box with a hover failure label (`Grid.svelte:2341-2351,2929-2933`). Whether they appeared in the QA run could not be settled from source.
- The display divergence is real: `commitDiff` applies the revert values optimistically before the PATCH (`Grid.svelte:1232-1235`), and a 422 keeps the written values on the cells under the error state while the server keeps the pasted values (`Grid.svelte:1206-1214`). The row looks restored; the server is not.

Scope corrections:

- Not paste-specific: any write path that re-sends a loaded cell whose stored integer is past 2^53 fails the same way — for example the undo of a single-cell edit on such a cell goes through the same `before` path. Redo is unaffected (it re-sends the typed `after` values, `Grid.svelte:1347-1368`). The paste path is where the tester met it, not the cause.
- Sibling probes: `money` round-trips — its wire form is `{value: decimal string, currency}` by design (`src/doctype/field_types/money_type.cr:5-11,31-76`), so the undo's money object is accepted. `duration` stores integer seconds, but the duration grammar cannot produce a value past 2^53 seconds (`coerce.ts:142-153`); date, datetime, period, enum, color, reference, and boolean are strings or booleans and round-trip. `integer` is the only realistic type with the gap (int64 up to 2^63-1 against the JS safe range 2^53-1).
- A second, code-verified path to the same symptom: the undo history records each op when its PATCH resolves (`writeQueue.ts:86-97`), and `popUndoAction` returns only the resolved entries of the newest action (`writeQueue.ts:181-195`). A ⌘Z pressed while one row's paste PATCH is still in flight reverts only the resolved rows — no error, and the remaining row reverts on the next press. The documented "one paste = one undo unit" (`writeQueue.ts:14-23`) holds only once every row PATCH has resolved.

## Veracity

The reported behaviour holds: the paste lands, ⌘Z reverts row 1, row 2's undo PATCH carries a quoted `f_int`, the backend answers 422 `invalid_type` "must be an integer", no toast appears, and the data is left half-reverted server-side. Three report claims do not hold. The root cause is not a paste snapshot of display strings — the snapshot stores the row model's values, and the model itself carries big int64 values as strings because the lossless response parse quotes them (`DocumentDataSource.ts:73-79`, `losslessJson.ts:58-83`). The failure is not paste-path-specific — any re-write of a big-int64 cell (single-cell undo included) fails identically. And the source sets per-cell error frames on the failed write, so "no error frame" contradicts the code path, though the runtime observation could not be settled from source. Verdict: PARTIAL.

## How to repeat

1. ⇄ `POST /Api/<domain>/<Doctype>` twice with content rows for a doctype with `string`, `integer`, and `money` fields; give row 2's integer a value past 2^53, e.g. `-9223372036854775`.
2. 🖎 Open the collection view with surface `grid` over the doctype. The integer cell renders `-9223372036854775` — the lossless parse keeps it exact for display.
3. 🖎 Select the first cell of row 1 and paste the TSV block `Pasted1⇥1,234.56⇥$ 85,000.00⏎Second⇥5⇥3.50`. Row 1's integer cell fails coercion (`1,234.56` is not an integer) and keeps its value under a marked frame; its string and money cells land. Row 2 lands in full — PATCH `{"f_string":"Second","f_int":5,"f_money":{…}}` → 200.
4. 🖎 Press ⌘Z. Row 1 reverts — PATCH `{"f_string":"S-000","f_money":{…}}` → 200. Row 2's undo PATCH re-sends the loaded pre-paste values verbatim: `{"f_string":"S-edge","f_int":"-9223372036854775",…}` — the integer quoted → 422 `invalid_type` "must be an integer". No toast; the written cells take error frames (per the code) and display the restored values while the server keeps the pasted values.
5. ⇄ `GET /Api/<domain>/<Doctype>/<row2-id>` → `f_int` is still `5`; the undo never happened server-side.

## Fix options

1. Fix the wire form for big integers, client-side. The write path that re-sends loaded values (grid commit/undo/redo) needs a field-type-aware serializer that emits an `integer` field's lossless string as a raw JSON numeric literal — built from `BigInt` or the exact digit string, never through `Number()`, which rounds past 2^53 and would change the value silently. Trade-offs: a new serializer on the write path (no lossless stringify exists today); it must be type-aware so digit strings in text fields stay quoted; it fixes undo, redo, and every other re-write of loaded values at once; no server change; existing data safe.
2. Make a failed undo loud. `undo()` fires the revert writes with `void` and cannot see rejections (`Grid.svelte:1337`); collect the outcomes and toast a failure count. The per-cell error frames already carry the reason (`Grid.svelte:1266-1289`); the toast removes any chance of missing the partial undo. Trade-offs: small, isolated change; complementary to option 1, not a fix alone.
3. As filed — capture typed values in the paste snapshot: does not fix anything. The snapshot already stores the row model's values (`Grid.svelte:1221-1237`); the string enters the model at response-parse time, before any snapshot. Reject as stated; its intent — exact values on the wire — is option 1.
4. Coerce display strings back to numbers at undo time: reject. `Number()` rounds past 2^53, so the undo would silently write a different integer; string parsing also drags in locale and formatting concerns.
5. Let the backend accept an exact-integer decimal string for `integer` fields (parse, then range-check). Trade-offs: fixes every client at once and needs no migration; but it widens the wire type contract the QA report itself calls correct, and every caller could then send quoted integers.
6. Docs only: document the 2^53 trade-off — the lossless parse quotes big integers for display exactness, and grid undo/redo cannot revert such cells. Trade-offs: zero risk; the silent server-side divergence on undo remains.

**Recommendation:** options 1 + 2 — carry big integers exactly on the write path and make a failed undo impossible to miss, keeping the backend contract strict.
