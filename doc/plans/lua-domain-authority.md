# Plan — Lua domain authority

Status: **draft — blocked by D1, D8, D11, D15, and D17. No implementation approved.**

Target baseline: **`origin/master` at `b5c174c8`**, including the F01 merge from PR #35.

This plan separates Lua authority from the main [`unified-document-access.md`](unified-document-access.md) refactor. It replaces the earlier account/capability proposal, which was over-designed and internally inconsistent.

No specs were run for this document. Test results quoted here are review-agent reports.

## 1. Required outcome

Define one explicit authority for every runtime Lua VM.

The authority must answer:

- Which domain owns the script?
- Which document reads and writes may the script perform?
- When may a domain grant allow foreign read access?
- Which platform scripts receive authority in `core`, `iam`, and `app`?
- How are the original actor and executing domain recorded in audit data?
- Which operations are read-only, including lazy migration?
- What transaction and event-queue rules apply to nested writes?

Global `AuthContext.system` must not remain the implicit Lua authority.

## 2. Current behaviour that constrains the design

### 2.1 Published foreign-access features

Granted foreign hooks and Lua reads are documented as gates G3 and G4 in `doc/backend/domain-grants.md`.

`site-docs/examples/brightwater/equipment.facet-domain/hooks/1-booking-drives-stock.lua` reads `rentals.BookingLine` from an `equipment` hook through an active grant.

Therefore, absolute foreign-access prohibition is a published-feature retirement. It needs an inventory and deprecation path. It must not happen as a side effect of a refactor.

### 2.2 Platform-seeded scripts

Direct seed calls found in the inventory are same-domain calls in:

- `core.CollectionView`
- `core.Comment`
- `core.DocumentView`
- `core.SchematicLayout`
- `core.DomainEditor`
- `iam.Roles`

These scripts make “every VM needs authority” incompatible with “no authority for `core` or `iam`”.

`data/seeds/core.Webhook/script.lua` also calls `util.role_has_channel`, which reads `iam.Roles`. Removing all fixed `iam` utilities outside `iam` would break webhook authoring.

### 2.3 Transaction and read-side constraints

- F01 is merged, but compute and Lua list paths can still reach `Document::Migrate.call` through `Document::List`.
- Direct Delete and Action calls can deadlock against lazy migration under F17.
- Savepoints exist by default, but `ignore_if_set` bypasses them.
- F19 is code-confirmed: savepoint rollback does not remove events from the fiber-local queue.

These are prerequisites, not reasons to keep global system authority.

## 3. D1 and D8 — foreign-access semantics

The owner must choose one model.

| Model | Meaning | Consequence |
|---|---|---|
| A — absolute confinement | Lua may access only its own domain | Retire G3/G4 for Lua, migrate foreign hooks and scripts, and update the Brightwater example and public docs |
| B — grant-mediated access | Lua has full own-domain authority; foreign reads require an active grant and field projection | Preserves published G3/G4. Every ungranted direct and indirect path must be blocked |

**Review-agent recommendation:** model B.

This is not an owner approval. The owner’s earlier statement that Lua “should not have access to other domains” must be clarified before implementation.

### Rules required under model B

- Own-domain reads and writes use the explicit domain authority.
- Foreign writes are denied.
- Foreign reads require an active grant for the exact source doctype.
- Returned foreign content is projected through the grant.
- Foreign metadata must not bypass the projection.
- Filters, sorts, totals, and row membership must not expose ungranted fields.
- A grant on one path must not widen another path or another domain.
- Ungranted reference, replication, notification, artifact, utility, and raw-SQL paths are denied.

### Rules required under model A

- Deny every foreign Lua-reachable read and write, including indirect paths.
- Disable or migrate foreign-source hooks.
- Inventory deployed scripts before enforcement.
- Publish a deprecation path and update G3/G4 documentation.

## 4. D17 — identity model

### Option A — in-process domain principal

The review agent recommends an in-process `Principal::Domain(name)` with a reserved actor id such as `system:domain:hr`.

Properties:

- The runtime provisions the authority from the owning domain.
- No account row, backfill, capability generation, or reconciler is required.
- The domain binding comes from the script context, not from a mutable role.
- The reserved actor id follows the existing `system:package` pattern.

This is the simplest model and can be described as system-provisioned without a real account row.

### Option B — real service-account row

Use a real `iam.Account` row only if admins must see or disable the identity per domain.

This model needs:

- Provisioning and revocation on every domain lifecycle path.
- Generation safety for drop and recreate.
- A boot reconciler.
- An immutable domain binding outside mutable role and domain content.
- A rollout and backfill plan.

A mutable `iam.Roles` document must not be the security boundary.

### Principal-dispatch prerequisite for either option

Any new principal variant must be exhaustive and fail closed. Current code has non-exhaustive branches in `RoleAuthority`, `EnforcerSupport`, `AuthContext`, `FieldVisibility`, script actor construction, and provenance.

Do not add a principal variant and rely on the existing default branches.

## 5. D11 — platform scripts

The review agent recommends giving `core`, `iam`, and `app` scripts the same own-domain principal model as other domains.

Required companion change:

- Move the webhook role-channel check from Lua into a trusted Crystal authoring gate.
- Inventory every other fixed `iam` utility and control-plane read before exposing it to a platform script.
- Keep platform-internal metadata reads separate from Lua-readable document access.

This proposal resolves the current contradiction, but it is not approved.

## 6. Execution-context rules

| Context | Proposed rule |
|---|---|
| Doctype create/update/delete hook | Explicit owning-domain authority; original caller retained for context and audit |
| Named action and action-driven update hook | Same as lifecycle hooks |
| Computed fields | Own-domain or approved granted reads; no writes, including lazy migration |
| Parent recompute | Parent-domain authority and an explicit recompute write capability |
| Schema migration | Pure and capability-free under D9 |
| Domain event hook | Owning-domain authority; foreign source allowed only under the chosen D1/D8 model |
| Scheduled hook | Owning-domain authority |
| Authoring validator | No document I/O |
| Nested script execution | No authority widening; preserve cause, provenance, original actor, and reentrancy |

## 7. Indirect-I/O inventory

Every path needs an explicit decision. Changing only qualified `document.*` arguments is insufficient.

| Path | Rule under review-recommended model B |
|---|---|
| Same-domain `document.get/list/create/update/delete` | Allow subject to structural validation and explicit server-owned write capabilities |
| Foreign `document.get/list` | Allow only with an active grant and projected output |
| Foreign `document.create/update/delete` | Deny |
| Foreign-source domain hook | Allow only with G3 and projected event content |
| Foreign reference validation | Deny unless a separately approved grant-aware resolver covers it |
| Replication caused by Lua | Deny unless a separately approved platform-mediated exception covers it |
| Foreign display-name or search resolution | Do not expose ungranted values to Lua or caller-visible derived output |
| `notification.send` | Restrict recipients and document references to an approved mechanism |
| Fixed `iam` utilities outside `iam` | Remove or move to Crystal; fix `core.Webhook` first |
| Artifact attachment | Require an explicit capability decision |
| Sidecar target in another storage domain | Apply the chosen foreign-access rule; do not assume host authority covers it |
| Tombstone read | Live-only unless a separate same-domain capability is approved |
| Raw projection fetch | Route through the canonical read/query operation and its authority check |

Model A denies every foreign row in this table.

## 8. D10 — atomicity and F19

The review recommendation is one outer transaction per top-level Lua fire, with real savepoints for nested operations.

Before implementing it:

1. Fix F17 self-locking in Delete and Action.
2. Fix F19 event-queue rollback.
3. Define when `ignore_if_set` is allowed.
4. Specify which failures roll back the complete fire and which can be caught with `pcall`.
5. Prove that events from rolled-back writes are never published.
6. Define lock duration, deadlock retry, and scheduler-lease behaviour.

Changing to one atomic fire changes current partial-commit behaviour. It needs owner approval and release notes.

## 9. D15 — audit identity

The review proposal is:

- Keep the original actor as `actioner_id`.
- Add the executing domain to provenance.

D17 also proposes a reserved actor such as `system:domain:hr`.

The design must define where each identity appears. Do not store two meanings in one ambiguous field.

Specify at least:

- Mutation `actioner_id`.
- `ctx.actor_id`.
- Executing domain or principal in provenance.
- Original actor for event hooks, scheduled hooks, imports, and package work.
- Cause parent and trace preservation.

A real account-row model may need additional capability identity. An in-process model should not add account provisioning only to solve audit display.

## 10. D16 — database routing

D16 is deferred to `db-per-domain-placement.md`.

The Lua plan must not assume that identity, control-plane metadata, and domain data share one database or transaction.

If a real account-row model is selected, provisioning must fail closed across partial failure. Do not claim a cross-database transaction.

## 11. Rollout

### Required inventory

- Deployed Lua scripts and qualified foreign reads.
- Foreign-source hooks and their grants.
- Lua-driven foreign references and replication.
- Notification and artifact paths.
- Scripts that rely on tombstone reads or lazy migration during reads.
- Scripts that rely on partial hook commits.
- Platform scripts that call fixed `iam` utilities.

### If model A is selected

- Publish a deprecation path for G3/G4.
- Migrate foreign hooks and examples before enforcement.
- Drain old workers before claiming that foreign access is impossible.

### If model B is selected

- Preserve granted behaviour and add negative tests for every ungranted indirect path.
- Audit grant-projected metadata, filters, totals, and derived values.
- Roll out by domain after boundary tests.

### If a real account row is selected

- Backfill disabled or pending identities.
- Provision and revoke through every domain lifecycle path.
- Use fresh generations after drop and recreate.
- Enable domains individually after tests.

No backfill or reconciler is needed for the in-process principal option.

## 12. Spec strategy

Cover:

- Same-domain and foreign qualified names.
- Granted and ungranted foreign reads and hooks.
- Foreign writes.
- Indirect reference, replication, notification, artifact, utility, and raw-SQL paths.
- Grant-projected content, metadata, filters, totals, and derived values.
- `core`, `iam`, and `app` platform scripts.
- Webhook authoring after the channel check moves to Crystal.
- Compute and Lua list calls that must not migrate.
- Direct Delete and Action against lazy migration.
- Nested rollback followed by outer commit, with event-queue assertions.
- Original-actor and executing-domain audit attribution.
- Account disablement and generation mismatch only if D17 selects a real account row.
- Split-database behaviour only when the placement plan defines it.

## 13. Owner decisions required

1. **D1/D8:** absolute foreign-access prohibition, or only prohibition without a grant?
2. **D17:** is an in-process domain principal with a reserved actor sufficient, or must admins see and disable a real account row per domain?
3. **D11:** may `core`, `iam`, and `app` scripts use the same own-domain principal, with webhook channel validation moved to Crystal?
4. **D10:** is one top-level Lua fire atomic after F17 and F19 are fixed?
5. **D15:** where do the original actor, reserved domain actor, and executing domain appear in audit data?

Until these are answered, the main document-access refactor may continue only with its independently unblocked fixes.
