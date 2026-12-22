# Plan — Unified document access and CRUD

Status: **active cleanup — the shared access path and all 15 Copilot review fixes pass the local full suite. Architecture refactor and policy-dependent work remain open as marked.**

Target baseline: **`origin/master` at `b5c174c8`**. The commit was fetched and inspected for this revision. PR #35 merged the F01 work at 16:24 on 2026-12-21.

Implementation and review fixes are on `fix/unified-document-access-review`, based on the target baseline and the subsequent PR #36 commits.

## 1. Evidence convention

This plan uses three evidence labels:

- **Verified:** inspected directly in the fetched Git tree for this revision.
- **Reported:** tested or reproduced by the independent review agent, but not rerun for this revision.
- **Open:** not adequately reviewed or still awaiting a policy decision.

To prevent another citation drift, this revision cites **files and symbols**, not line ranges. The review agent reported that 56 of 63 old ranges were unchanged, five moved, and two differed. Those old ranges are retired.

### Verification status

| Item | Status |
|---|---|
| F01 merge | **Verified.** `b5c174c8` is the PR #35 merge of `657c41a6` into `6d32d3bc`. The six-example spec exists at `spec/http/lazy_migration_integrity_spec.cr`. |
| Six F01 examples | **Reported passing** on `b5c174c8`. Not rerun for this revision. |
| Parallel-read `409` | **Reported fixed by F01.** The probe changed from `200/409` on `6d32d3bc` to `200/200` on `b5c174c8`. The open-defect note was removed from `doc/plans/README.md`. |
| F02, F04, F07, F09, F10 | **Reported confirmed.** F04 was confirmed through the real `create_document` agent tool. |
| Characterization specs | The message reports **14 passing examples** and separately references a **15-example** `access_characterization_spec.cr` attachment. The attachment is not present in the local tree. Reconcile the count and integrate the spec before using it as the Phase 1 baseline. |
| Wider checks | **Reported:** 4,274 examples passed across documents, doctypes, HTTP, RBAC, agent tools, audit, and related areas. `ameba` was clean. |
| Full suite | **Passed locally on 2026-12-22:** 9,660 examples, 0 failures. The GitHub `backend-full` gate remains required for the pushed commit. |
| Lock miss and initially blocked read | **Reported as normal read behaviour; no separate change requested.** This does not close the new post-lock authorization finding F18. |
| F13, F15, smaller F05 paths, and provisioning details | **Open.** The characterization message does not prove coverage for every previously unchecked path. |

---

## 2. Goal and implementation gate

Create one internal document-access model for HTTP, MCP, agent tools, and eventually Lua.

The target state provides:

- The same CRUD, action, list, and aggregate behaviour for flat documents, owned children, and sidecars.
- One owner for class grants, row scopes, relation checks, app-grant ceilings, and field visibility.
- One query plan for list, count, and aggregate operations.
- One presentation policy for content, metadata, selected fields, and derived values.
- One transaction, locking, and event-queue contract.
- Less duplicate code after the old paths are removed.

### Implementation gate

A policy decision blocks **only the work it affects**.

The independent defect fixes in Phase 1 and the event-queue fix in Phase 2 may start without waiting for the Lua decisions. Do not start policy-dependent sidecar-scope, candidate-scope, or Lua-authority changes until their decisions are approved.

### Non-goals

- No single large rewrite of the document store.
- No move of the policy engine into PostgreSQL RLS.
- No global removal of domain grants.
- No Lua identity, provisioning, or foreign-access change in this plan. Those subjects belong to [`lua-domain-authority.md`](lua-domain-authority.md).
- No treatment of the local full suite as a replacement for CI. The GitHub full-suite gate remains required.

---

## 3. Decision register

Recommendations from the review agent are not owner approvals.

| # | Subject | Current status |
|---|---|---|
| D1 | Lua authority over its own domain | Own-domain authority was confirmed. **Foreign-read semantics remain open:** absolute prohibition or only prohibition without a grant. |
| D2 | Parent read on child create | **Confirmed.** Require parent read and the required create grants. For deep chains, use every ancestor and every required level. |
| D3 | Host and sidecar scope legs | **Nested sidecar targets are closed to named scopes.** Authoring and runtime refuse them because the route cannot enforce them unambiguously. Host-prefix behavior is unchanged. The broader host action-scope model remains open. |
| D4 | Tombstone errors | **Confirmed.** Missing and row-inaccessible rows use `404`; `410` requires equivalent relation and scope success on the tombstone. |
| D5 | Class-level error | **Confirmed on 21 December 2026.** The class gate runs before a target row read and answers `403` for existing and missing rows. After the class gate passes, row denial and missing rows use `404`. |
| D6 | Sidecar grant implication | **Host-prefix implication stays unchanged for this PR.** No role migration is included. A future explicit-nested-grant rule and any role migration remain open policy. |
| D7 | Candidate-row scope | Policy open. The review agent validated an **aliased-subquery mechanism**; see §6.3. Do not use write-check-rollback or the failed CTE form. |
| D8 | Foreign Lua exceptions | Open with D1. Review recommendation: preserve grant-mediated G3/G4 and block every ungranted path. |
| D9 | Migration Lua I/O | Open. Recommendation: keep migrations pure and capability-free. |
| D10 | Lua fire atomicity | Open. Recommendation: one outer transaction per top-level fire. F19 must be fixed before expanding savepoint use. |
| D11 | Platform-script authority | Open. Review recommendation: give `core`, `iam`, and `app` scripts the same own-domain principal and move webhook channel validation to Crystal. |
| D12 | Server-owned fields | Open. Recommendation: full data visibility, structural validation remains, and server-owned writes need explicit capabilities. |
| D13 | Trash and history content | Open. Recommendation: preserve masked retained content after scope success. |
| D14 | Sidecar named actions | Open. Recommendation: forbid initially or add a host-aware route. |
| D15 | Lua audit identity | Open. Review proposal: keep the original actor as `actioner_id` and add the executing domain to provenance. Reconcile this with the reserved domain actor in D17. |
| D16 | Cross-database provisioning | **Deferred** to `db-per-domain-placement.md`. |
| D17 | Lua identity model | Open. Review recommendation: an in-process domain principal with a reserved actor such as `system:domain:hr`. Use a real account row only if admins must see or disable it per domain. |

### Four immediate owner decisions

1. **D1/D8:** forbid every foreign read, or only foreign reads without a grant? The review agent recommends the second.
2. **F02/D3/D6:** should a scoped host `update` cover comments on every readable host? The review agent says no and proposes applying the host’s action scope to its sidecars.
3. **D17:** must Lua have a real account row, or is a system-provisioned in-process domain principal enough?
4. **D11:** may platform scripts use the same own-domain principal, with webhook channel validation moved to Crystal?

---

## 4. Findings register

| ID | Finding and evidence | Current disposition |
|---|---|---|
| F01 | Lazy migration could overwrite newer writes and resurrect tombstones. PR #35 changed `Document::Read` and `Document::List` to hold locks in transactions and added six specs. | **Fixed in the target baseline for the covered cases.** Merge verified; F18 is partly addressed locally (see F18). |
| F02 | `SidecarHandler` and `skip_authorization` bypass nested row scopes. Sidecar create also enables system writes for the whole body. | **Fixed for the reviewed paths.** Sidecar create exempts only its declared reference column. The handler proves the full host chain with the normal single-row read enforcer before it trusts that reference. Nested sidecar scoped grants are refused at authoring time and runtime. The broader scoped-host policy remains open under D3/D6. |
| F03 | Derived-output masking differs between list, read, resolve, and HTTP metadata. | **Medium, mainly legacy definitions.** Current authoring rejects tagged shared templates. Presenter missing-definition behaviour and named-scope visibility remain separate open items. |
| F04 | HTTP, MCP, and cascade child operations use different parent and composition checks. | **Partly fixed; cleanup in progress.** Child create derives the full stored chain and treats URL parents as its suffix. Trusted definition-child creates require a live parent, and ancestor errors no longer disclose ids. Cascade delete uses the direct delete gate, which fixes system deletes below an orphaned target. The full suite passes. Consistent lock order remains under F17. |
| F05 | Lua has direct and indirect cross-domain paths. | Move analysis and decisions to the Lua plan. Do not change foreign behaviour under D8 yet. |
| F06 | A mutable service-account role is not an immutable domain boundary. | Move to the Lua plan’s D17 identity decision. |
| F07 | Nested scope authoring can resolve an alias on the wrong definition when a leaf names a sidecar or a composition child. | **Fixed by refusing the unsupported shape.** `RBAC::Validator` rejects named scopes on nested sidecar targets before alias resolution. Runtime also refuses stored scoped grants when every matching grant names the nested sidecar path. Flat sidecar scopes and composition-child scopes keep their existing rules. |
| F08 | Create, update, and action lack uniform candidate-row scope semantics. | Policy blocked by D7. Use the aliased-subquery proposal if approved. |
| F09 | Atomicity depends on transport and `ignore_if_set`. | **Reviewed transaction cases are fixed.** Event scopes name their connection and parent only on that connection. Rollback discards owned events, and top-level rollback keeps its existing unscoped-event cleanup without dropping another connection's scoped events. Failed `COMMIT` and `RELEASE SAVEPOINT` clean up their frame without replacing the original error. D10 remains open. |
| F10 | Restore and rollback can reveal state before authorization. Other tombstone paths also differ. | **Restore ordering fixed locally (2026-12-21).** `Audit::Restore.preflight` locks and authorizes the any-state target before history inspection. The full suite passes. Other tombstone paths stay in Phase 4. |
| F11 | WebSocket has independent subscription, revocation, delete-event, and payload policy. | Open for Phase 4. |
| F12 | HTTP and agent pre-work can change denial order. Special core writes and multipart ordering need review. | Open for Phase 3. Multipart ordering is not confirmed by the latest characterization run. |
| F13 | Nested field-visibility paths are not explicit. | Open; not independently reviewed in the latest run. |
| F14 | Lua provisioning, routing, and audit cross domain boundaries. | Move to the Lua plan. D16 is deferred. |
| F15 | Sidecar authoring, cache, reconciliation, and fan-out paths need review. | Open; not independently reviewed in the latest run. |
| F16 | Existing scripts and docs encode current Lua behaviour. | Move to the Lua plan and its rollout inventory. |
| F17 | Direct `Delete` and `Action` calls can deadlock against lazy migration. | **Fixed in the PR #36 working tree.** `RowAccess.lock_chain` locks real ancestors root-first, then the target. `lock_chains` deduplicates and orders the full cluster lock set, including shared ancestors, then rechecks every chain. `Doctype::Update` holds the definition lock before its first read and takes the domain lock later. Routes and agent tools do not lock document rows. Contention, cluster, reparent, and eight-ancestor specs pass. |
| F18 | Lazy migration does not re-check row authorization after waiting for the lock. A row can move out of scope and still be returned once. | **Fixed for single reads; list totals remain open.** `Document::Read` checks the fetched target state before the initial answer and after the migration lock. Live targets require live ancestors; only deleted targets use the tombstone-aware check. Tombstone labels follow the same field-visibility rule as lists. `Document::List` can still report a stale total after it omits a row. |
| F19 | Savepoint rollback can publish rolled-back events or discard another connection's committed events. | **Fixed.** Each scope records its connection and same-connection parent. Rollback removes only owned events, except for the existing top-level unscoped-event cleanup. Specs cover a second connection committing inside a savepoint, top-level rollback, unscoped events, failed `COMMIT`, and failed savepoint cleanup. |

---

## 5. Target architecture

```mermaid
flowchart TD
    A[HTTP adapter] --> D[Document operations]
    B[MCP and agent tools] --> D
    C[Lua adapter — separate plan] --> D
    D --> T[Target resolver: flat, child, sidecar]
    D --> P[Central access policy]
    P --> F[Shared field policy]
    D --> Q[One query plan for list, count, aggregate]
    D --> U[One unit of work]
    U --> W[Existing validation and lifecycle pipeline]
    W --> M[Mutation::Client and PostgreSQL]
    D --> V[One full-response presenter]
    V --> A
    V --> B
    V --> C
    E[WebSocket subscribe and dispatch] --> P
    E --> V
    G[Audit and restore preflight] --> P
```

### 5.1 Thin transports

Transports parse input, build the target and access context, call the operation, map structured errors, and serialize the result.

They must not pre-lock rows, duplicate parent checks, compile filters, or mask content.

### 5.2 Explicit targets and access decisions

Use separate target values for flat documents, complete child chains, and sidecars.

Each access target carries grant, row, definition, context-set, and field-visibility coordinates. The resolver verifies schema relations and actual row links.

Replace broad bypass booleans with structured decisions. Trusted authority may replace a permission check, but not existence or relation proof. Public entry points must not default to global system authority.

### 5.3 One query plan and presenter

List, count, and aggregate consume one plan containing lifecycle, relation, RBAC, caller-filter, field-visibility, sort, and aggregate rules.

Caller filters and system-owned relation predicates have different origins.

One field policy governs reads, writes, filters, sorts, selects, aggregates, named scopes, metadata, and derived values. One presenter owns the complete outward projection.

### 5.4 One unit of work

The operation pipeline owns connection mode, resource route, transaction boundary, lock order, authorization under lock, savepoints, event-queue rollback, and outermost-commit flushing.

---

## 6. Relation and query contracts

### 6.1 Child create

The shared create operation must:

1. Resolve the complete composition path.
2. Verify every actual `parent_id` link.
3. Require a live parent chain.
4. Require read access to every ancestor and its row scope.
5. Require the create grant at every required level.
6. Apply the app-grant ceiling to every required leg.
7. Use one parent-first lock order.

Compound create authorizes read on each new parent after insert and before creating its children. Failure rolls back the complete operation.

HTTP, MCP single, MCP batch, and the real `create_document` tool must supply the same access request. Cascade delete uses the same composition model as direct nested delete.

### 6.2 Sidecar coordinates

Build host and sidecar access targets from the host definition and `SidecarRef`.

Keep these coordinates separate:

- Grant domain and path.
- Row domain and doctype.
- Definition domain and doctype.
- Context-set domain.
- Field-visibility path.
- Host-target relation.

Fix F07 authoring validation before implementing the runtime dual-leg model. Derive the sidecar definition from `SidecarRef`, not from the grant path.

The final create/read/list/aggregate/update/delete algorithm remains policy-dependent under D3, D6, and D7. Do not implement it until those decisions are approved.

### 6.3 D7 candidate evaluation mechanism

D7 policy is still open. If candidate-row scope is approved, the review agent validated this **aliased-subquery** form with the existing compiler:

```sql
FROM (
  SELECT $1::text AS id, $2::jsonb AS content, $3::jsonb AS meta
) AS projections
```

Reported probe results:

- A valid candidate was allowed.
- A wrong owner was denied.
- An out-of-scope parent was denied.

A CTE named `projections` failed with a SQL error. The cause is not proven. Do not use that CTE form, and drop write-check-rollback from the plan.

Before implementation, add specs for parent-chain subqueries, every required bound column, field visibility, placeholder numbering, and error mapping. Confirm that each subquery reads the intended real table or candidate relation.

---

## 7. Tombstone and error contract

D4 and D5 are confirmed.

| State | Normal caller result |
|---|---|
| Missing | `404`; omission in collections and reference batches; no WebSocket frame |
| Live, relation and scope allowed | Perform the operation |
| Live, relation or scope denied | `404`; omission or suppression |
| Tombstoned, relation and scope allowed | `410` for ordinary read/update/repeated delete and action refusal; restore may write |
| Tombstoned, relation or scope denied | `404`; omission or suppression |
| Wrong parent or host | `404` in every lifecycle state |
| Trusted caller | Trust may replace scope only; missing and wrong-relation rows remain `404` |

Write paths use this order:

1. Apply the class gate. A denial answers `403` before a target row read.
2. Resolve the id and lock the any-state chain. A missing target answers `404`.
3. Compare the URL parents under the lock. A mismatch answers `404`.
4. Evaluate relation and action scope in live or tombstone mode. A denial answers `404`.
5. Answer `410` for a visible tombstone.
6. Apply field policy.

Lazy migration must also re-check authorization on the current row after lock acquisition; see F18.

Retained content may evaluate scope and relation. Ordinary `410`, reference expansion, derived labels, search, and WebSocket frames must not return it. Content-dependent scope fails closed after pruning.

Restore and rollback authorize the target before inspecting mutation history. Trash and history content remains subject to D13.

---

## 8. Implementation phases

### Phase 1 — Small defect fixes; start now

These fixes do not require the four Lua decisions.

1. **Sidecar `edited_at` and route-owned writes**
   - Separate caller-submitted fields from route-owned fields.
   - Remove whole-body `allow_system_writes` from sidecar create.
   - Cover `core.Comment.edited_at` and a generic `read_only` sidecar field.

2. **F04 child creation**
   - Add one relation resolver for actual parent links and composition grants.
   - Require ancestor read and per-level create grants.
   - Cover HTTP, deep create, compound create, MCP batch, and the real `create_document` tool.

3. **F07 authoring validation**
   - Reject named scopes on nested sidecar targets before alias resolution.
   - Cover cross-domain sidecars and a leaf shared by a sidecar and a composition child.
   - Refuse the same stored grant shape at runtime.

4. **F10 restore ordering**
   - Lock and authorize the any-state target before reading mutation history.
   - Make denied live, missing, and deleted targets non-disclosing.
   - Invert the characterization examples that currently pin `409`/`403` state disclosure.

5. **F17 self-locking Delete and Action**
   - Make each service acquire its own row lock before authorization, hooks, and persistence.
   - Define one lock order and update direct callers in Lua delete, sidecar sweep, and domain builder.
   - Add direct-service deadlock specs against lazy migration.
   - Do not remove transport pre-locks until these specs pass.

6. **F18 post-lock authorization**
   - Re-run row authorization on the current row after migration lock acquisition.
   - On failure, return `404` or omit the row and do not migrate or return its new content.
   - Cover a row that moves out of scope while read and list wait for the lock.
   - Evaluate whether list should restart its query instead of authorizing each migrated item.

The F02 scoped-host leak is **not** in this unblocked list. It waits for the host-scope decision.

Status (2026-12-21): deep single-depth create, trusted definition-parent proof, hidden ancestor ids, orphan cascade delete, and tombstone visibility are fixed. The shared root-first lock and access path is implemented, and the full suite passes. List totals remain open; F18 still uses per-item authorization, not a query restart.

### Phase 2 — Event queue and unit of work

1. Fix F19 before expanding Lua savepoint use.
   - Associate queued events with transaction depth or an equivalent mechanism.
   - On savepoint rollback, discard only events from the rolled-back scope.
   - Preserve events from the still-valid outer scope.
   - Keep top-level rollback discarding unscoped events and the rolled-back connection's events, without dropping another connection's scoped events.
2. Add specs for caught nested failure followed by outer commit, uncaught failure, and top-level rollback.
3. Define `ignore_if_set` semantics explicitly.
4. Approve D10 before wrapping Lua helpers in a new atomicity contract.
5. Remove transport pre-locks only after Phase 1 direct-service specs and Phase 2 event specs pass.

Status (2026-12-22): savepoint event scopes and `ignore_if_set` semantics are implemented. Scope ancestry and removal use the owning connection. Failed transaction exits clean up their own frame and preserve the original error. Cross-connection regression specs and the full suite pass. Transport pre-locks are removed.

### Phase 3 — Central document access

- Introduce target coordinates, structured access decisions, and the shared row resolver.
- Move list, count, and aggregate onto one query plan.
- Unify field policy and the full-response presenter.
- Implement D7 only after its policy and aliased-subquery design are approved.
- Review special `core.DocType`/`core.Domain` writes and multipart ordering before changing them.
- Remove duplicate route and agent validation after the common path covers it.

### Phase 4 — Audit and WebSocket

- Complete remaining tombstone, ancestor, trash, and history behaviour under D4, D5, and D13.
- Use central relation and access policy for WebSocket subscribe and dispatch.
- Recheck revocation, app-grant state, and delete-event delivery.
- Review backrefs, artifact refs, display names, search, ETags, and sidecar reconciliation under F15.

### Phase 5 — Cleanup and final gates

- Delete obsolete flags, duplicate helpers, and old presentation paths.
- Update concern docs and the plans index.
- Run isolated specs during each phase.
- Require `make check`, full `make test` in CI, and `bin/ameba` at completion.
- Measure net LoC only after old paths are removed.

Lua implementation is not a phase in this plan. Use [`lua-domain-authority.md`](lua-domain-authority.md).

---

## 9. Spec strategy

### 9.1 Characterization baseline

Locate and integrate the review agent’s `access_characterization_spec.cr` attachment.

Reconcile the reported 14 passing examples with the referenced 15-example file. Mark each example as current valid behaviour or `DEFECT`. A fix must invert only the `DEFECT` examples.

Do not claim that this file covers F13, F15, every smaller F05 path, or provisioning unless those cases are present.

Status (2026-12-21): the characterization file is not present in the local tree.

### 9.2 New regression specs

Add focused specs for:

- Caller-supplied `edited_at` and generic route-owned sidecar fields.
- Real `create_document` child creation and deep wrong-parent linkage.
- Cross-domain sidecar scope authoring.
- Restore denial before history inspection.
- Direct Delete and Action deadlock against lazy migration.
- Row scope changing while read and list wait for the migration lock.
- Savepoint rollback followed by outer commit, proving that rolled-back events are not published.

### 9.3 Cross-surface matrix

Run shared policy cases through HTTP, MCP single, MCP batch, audit, and WebSocket where applicable. Compare the internal decision before comparing transport error mapping.

Cover flat, child, deep child, sidecar, and cross-domain sidecar targets; live, missing, tombstoned, wrong-relation, and pruned rows; visible, invisible, nested, route-owned, and derived fields.

Keep the Lua principal and foreign-access matrix in the Lua plan.

### 9.4 Final gate

The review environment could not complete the full suite because of memory limits. CI must run the complete suite. Local targeted specs and `ameba` do not replace that gate.

---

## 10. Expected code reduction

The reduction must come mainly from deletion.

| Area | Code to remove or collapse |
|---|---|
| HTTP routes | Relation authorization, pre-locking, and duplicate gates |
| `SidecarHandler` | Repeated host, grant, target, and error logic |
| Agent tools | Duplicate parent, filter, lock, and presentation logic |
| Read/list/resolve/responders | Separate masking and derived-label implementations |
| Document service signatures | Broad bypass booleans and default system contexts |
| WebSocket | Independent relation and authorization policy |

Do not add Lua accounts, generations, backfills, or reconcilers to this plan. Those subjects are conditional on D17 and belong to the Lua plan.

No numeric LoC target is justified before the target signatures are approved.

---

## 11. Behaviour change and rollout

- F01 is already merged in the target baseline. Do not implement it again.
- Phase 1 changes child-create, sidecar-write, restore, locking, and migration-authorization behaviour. Document each changed status and add regression specs.
- Nested sidecar named scopes are refused. The broader scoped-host behavior waits for the host-scope decision and any future role migration.
- Foreign Lua read behaviour remains unchanged until D1/D8 is decided.
- Do not schedule capability backfills, generation rotation, or reconcilers unless D17 chooses a real account-row model.
- Use append-only migrations for any schema change.
- Require CI for the full-suite gate and update generated documentation when public contracts change.

---

## 12. Next actions and current status

### Start now

- F18: fix list totals after post-lock omission and evaluate a bounded query restart.

- Measure lock wait on the deployed busiest aggregate, including Lua hook time, and record it in PR #36.
- Run `backend-full` on GitHub after the change is committed and pushed.
- Integrate the missing characterization baseline.

### Wait for owner decisions

- The broader F02 scoped-host sidecar behaviour and any future D6 role migration.
- D7 candidate-row scope policy and final mechanism approval.
- D1/D8 foreign Lua access.
- D11 platform-script authority and webhook validation.
- D17 Lua identity and D15 audit attribution.
- Other policy-dependent refactors marked in the decision register.

### Current status

- The PR #36 working tree has one shared access order and one root-first chain lock. Create, update, delete, action, restore, rollback, and sidecar writes use it. Routes and agent tools do not lock document rows.
- Update, repeated delete, and action return `410` for a visible tombstone and `404` for an invisible one. A class denial returns `403` for existing and missing rows. Delete and action finish event enqueue, recompute, and notifications inside their transactions.
- App grants and app discovery apply the action at every document level, or a domain-wide grant. Sidecar and `DocType` view exceptions stay unchanged. The concern docs and release note describe the breaking grant change.
- Real MCP JSON-RPC single and batch child-create specs pass. Multipart access-before-upload, sidecar contention, reparent, view, orphan, and app-path matrix specs pass.
- Local validation passes on 2026-12-22: `make check`, `make spec_defs_check`, `make license_check`, full `make test FAIL_FAST=` (**9,660 examples, 0 failures**), and `bin/ameba` (**1,295 files, 0 failures**). The 335 focused review examples also pass.
- The earlier simplification pass removed **153 production lines**. The 15 Copilot review fixes then added **150 net production lines** for connection-owned event scopes, full cluster lock ordering, conditional tombstone checks, service-owned doctype locking, and runtime sidecar-scope refusal. Shared denial-audit and visible-tag helpers limit duplication.
- Production is now **39 lines smaller than `a103415`** and **974 lines larger than `b5c174c8`**. Correctness decides these review fixes; net-negative line count is not a gate.
- Local profile only, not a production measurement: the grandchild-create race took **107 ms**, two grandchild writes with shared-parent Lua recompute took **141 ms**, and sibling writes with root Lua recompute took **148 ms**. These examples include lock waits and Lua hook time.
- External gates remain open: `backend-full` must run on GitHub for the pushed commit, and no deployed busiest-aggregate measurement is available. The draft PR skips the full GitHub jobs. List totals and the absent characterization baseline also remain open.
- Policy-dependent implementation remains blocked only for the affected work.
