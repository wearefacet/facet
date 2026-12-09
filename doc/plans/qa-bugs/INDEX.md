# QA bugs — F-series full re-run (2026-12-08)

One file per **open** finding. Each file records the finding as filed and its
verification against the envelope commit under test (source review, read-only).
F-IDs are provisional per sweep; triage to B-IDs is not done. The source
scenario evidence lives in the external QA repo
(`scenarios/feature-coverage/F0x-*/evidence/branch-0.2.7-2026-12-08/`).

## Sweep 2026-12-08 — full F01→F11 re-run against branch `0.2.7` @ `b3ed86c4`

Full re-run of every scenario of the F-series briefs, browser-first with
REST/CLI arrangement. Every scenario shipped (0 5xx on every stack); the report
carried 13 new findings and 15 re-observed open items. All 28 are verified here.

Verdicts: **18 CONFIRMED**, **9 PARTIAL** (behaviour holds, a detail or the
root cause is wrong), **1 INFIRMED**. Four report claims are contradicted by
the source — see **Corrections** below.

Severities are words: `low`, `medium`, `high`, `critical`. They map in order to
the QA report's four-step coloured-circle scale (the report's icons do not
render in all views).

### New findings

| ID | Sev | Verdict | Finding | Note |
|---|---|---|---|---|
| F02-N1 | medium | PARTIAL | Edit form accepts invalid color text, keeps old value | Silent-success holds, but the report's "without a field error" is wrong — `ColorInput` raises a `role=alert` on blur. Real gap: save is not blocked and the error is lost on the post-save navigation. B-118-style gate applies to structured fields only. |
| F02-N2 | medium | CONFIRMED | `If-Match` precondition header silently ignored | `If-Match` appears nowhere in backend source or docs; only `If-None-Match` is parsed, and only on read responses. Write routes emit the ETag but read no precondition. |
| F04-N1 | medium | CONFIRMED | Roles page hard-fails when the caller cannot list templates | The RoleTemplate 403 rejects the shared `Promise.all`; page shows "Forbidden — No doctype registry available." and never the editor. Degrade is cheap: `RbacEditor` already tolerates an empty template list. |
| F06-N4 | medium | CONFIRMED | Out-of-range ISO datetime filters match nothing instead of refusing | `to_utc_rfc3339` returns `nil` on out-of-range values and the filter compiler turns `nil` into a literal `FALSE` clause → 200 with zero rows. The Audit route 422s the same values. |
| F07-N4 | medium | CONFIRMED | E2E entrypoint wipes the instance on every backend restart | `backend-entrypoint.sh` runs `db_reset --yes seed:dev` unconditionally on every start. Not a product defect; `e2e/README.md` already warns. Fix options: opt-in env gate (default reset) or docs. |
| F07-N5 | medium | CONFIRMED | Reference validation conflates "missing" with "invisible" | Both the refused-lookup and empty-result branches emit the identical union message; the refusal is a class-level 403, independent of row existence, so the proposed wording stays leak-safe. |
| F08-N1 | low | CONFIRMED | Assistant artifact upload returns the grant id, not the artifact id | `upload_url` embeds the grant uid while `get_artifact` resolves only artifact ids; the grant→artifact mapping is neither durable nor 1:1 (sha256 dedup), so option (b) "resolve grant ids" is off the table. |
| F08-N2 | low | PARTIAL | GET on the conversation-create route answers 403, not 404 | The 403 holds, but the premise is wrong: the GET is captured by the generic document-read route (`domain=assistant, doctype=app, id=conversations`) and denied by its class-level RBAC gate. A grant-holding caller gets 404 — the status is grant-dependent. |
| F09-N1 | low | PARTIAL | SystemSettings assistant Name help text promises a blank the gate refuses | The 422 on `""` holds, but a "Reset to file" control exists on pinned rows and explicit `null` is the spec-pinned clear path. Real residual: the helper wording invites the 422 gesture. |
| F09-N2 | low | INFIRMED | `meta.migration_error` is invisible on the REST surface | Contradicted: the marker rides REST read and list meta since B-342, pinned by a shipped spec. Root cause of the confusion is a stale comment in `migration_retry.cr`. Residual gap: no list filter to enumerate stuck docs. |
| F10-N6 | high | PARTIAL | Grid undo of a pasted block sends quoted ints → 422 → row silently not restored | Failure holds (422, no toast, half-reverted row), but the root cause is NOT the paste snapshot: the lossless-JSON response parser quotes int64s past 2^53 in the row model, and undo re-sends them verbatim. Not paste-specific — any big-int re-write fails, single-cell included. Backend refusal is correct. |
| F11-N1 | low | CONFIRMED | New-template dialog marks the wrong field as required | All four claims verified: gate on Label, hint on Description, server accepts `""` (201), editor Save refuses. **Fixed:** the dialog gates Create on a non-empty description and both fields carry the marker — dialog, editor and docs agree; UI only, the server still checks key presence. |
| F11-N2 | low | PARTIAL | Duplicate template name refused silently | No pre-submit duplicate check exists, but Create is not disabled by a duplicate (an empty Label is), and a submitted duplicate gets a visible named 422 rendered in the dialog. |

### Re-observed open items

| ID | Sev | Verdict | Finding | Note |
|---|---|---|---|---|
| F01 | low | CONFIRMED | Fallback new-form field order alphabetical (Color before Name) | `parseFieldEntries` sorts alphabetically. Declaration-order fallback is impossible client-side: `projections.content` is jsonb, which drops object key order. |
| GRID-02 | low | CONFIRMED | Starter offers 4 layouts vs docs' 3 | 7 stale doc entries enumerated with exact lines (backend doctype-system doc, project-structure, list-view, 3 site-docs pages). Docs-only fix. |
| F06-01 | low | PARTIAL | Audit Channel column shows `facet` where the channel differs | The column renders the record's true channel; the only mapping is wire `session` → display `facet`, deliberate and tooltipped. Non-session channels render verbatim. |
| F06-N1 | low | PARTIAL | App-key runtime auth silently fail-closed | Carried over from the 2026-12-04 verification: fail-closed 401 while the key reports `active: true` is real; a WARN names the missing actions. Issuance gate still refuses only an empty intersection. |
| F07-N1 | low | PARTIAL | App wizard step order vs brief | Implemented order confirmed; every in-repo doc agrees with it. Non-defect — external brief alignment only. |
| F08-03 | low | CONFIRMED | Generic `POST /Api/assistant/conversations` → tools `[]` | Generic create installs a no-op registrar; client-supplied `enabled_tools` is stored but inert. Documented; real residual is a stale body-contract row in `doc/backend/http-layer.md`. |
| F08-04 | low | CONFIRMED | Seeded short-ids: `get_backrefs doc_id:"1"` → not found; `meta.target` double-qualified | `doc_id` goes verbatim to an exact-match read, and `meta.target` embeds the stored id verbatim. |
| F09-05 | low | PARTIAL | Session bearers die on backend restart | Mechanism real, but a persistent key is already supported (`JWT_SIGNING_KEY`, env-only by design) and required in every compose surface since 0.2.2. Reproduces only on bare dev/e2e, with a boot WARN. |
| F09-06 | low | CONFIRMED | `event_lag_check` WARN noise at `lag=0` | The age bound still fires at `lag=0`: age = now − last-delivered-id grows unboundedly on a quiet stream. The 2026-12-04 fix covered only the never-delivered (`0-0`) sub-case. |
| F11-01 | low | CONFIRMED | `/Configure/access/templates` has no sidebar nav entry | No sidebar entry, no palette entry, no nav-route member; the route exists; sole in-app path is the roles header link. **Fixed:** gated sidebar row + palette twin (`read iam.RoleTemplate`). |
| F11-02 | low | CONFIRMED | Name-immutability refusal names the NEW name | The script context root is the patch-merged doc, so the Lua message prints the new name in the "template id" slot. Fix is one Lua line via `ctx.doc_id`. **Fixed:** the message prints `ctx.doc_id`; the same fix landed on `iam.Roles` (seed + fixture). |
| F11-03 | high | CONFIRMED | "Copy of" start in the new-role dialog unreachable | The copy block renders only when the `roles` prop is non-empty; the only app call site passes `templates` but not `roles`. `c3411669` added only an aria-label. **Fixed:** the roles page passes the `roles` prop (mapped through `roleOptions`), so the copy choice renders whenever roles exist. |
| F11-05 | high | CONFIRMED | PATCH carrying `derived_from` → 200 and wipes the stored provenance | DATA LOSS: the strip deletes `derived_from` from the post-merge doc instead of restoring the stored value; persisted with 200. Frontend does not echo the key, so only raw read-modify-write API clients are exposed; no spec covers it. |
| F11-06 | low | CONFIRMED | Save-as-template + "make role follow it" leaves a false dirty state | The follow write changes refs under an unchanged role id; the re-baseline keys on role id only → dirty with zero keystrokes → `beforeunload` armed. Extra hazard: a Save click sends `template_refs: []` (detach). **Fixed:** the editor re-baselines from the refreshed role after a follow save — no false dirty flag, no detach path. |
| F11-07 | low | CONFIRMED | Impact dry-run grant-gated but not ceiling-gated | The impact route needs only `update iam.RoleTemplate`; the impact call has no level check, while the save is ceiling-checked. A lvl-40 caller previews a lvl-60 template's diff. |

### Corrections to the report

Claims the source contradicts, beyond the verdict column:

1. **F09-N2 INFIRMED** — `meta.migration_error` has been surfaced on REST read
   and list meta since B-342 (`src/http/responders.cr:255-259,285-291`), pinned
   by `spec/http/meta_migration_error_spec.cr`. The stale comment at
   `src/doctype/migration_retry.cr:40-41` likely produced the finding.
2. **F10-N6 root cause** — not the paste snapshot: `parseLosslessJson` quotes
   int64s past 2^53 in the row model (`frontend/src/lib/datasource/losslessJson.ts`),
   and the undo write re-sends them verbatim. Not paste-specific.
3. **F02-N1 detail** — the color editor does raise a field error on blur; the
   gap is that the error neither blocks save nor survives navigation.
4. **F08-N2 premise** — the 403 comes from the generic document-read route
   catching `GET /Api/assistant/app/conversations`, not from the create route.
5. **F09-05 / F09-N1** — a persistent JWT signing key and a settings
   "Reset to file" control already exist; the findings narrow to dev/e2e
   defaults and helper wording.

### Priorities for triage

Data-integrity first: **F11-05** (provenance wipe, 200). Then silent
failures that lose user work: **F10-N6**, **F02-N1**, **F04-N1**. Then
contract gaps: **F02-N2**, **F06-N4**, **F11-07**. The rest are
message/docs/UX polish.
