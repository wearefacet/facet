# F10-08 — scoped personal-view create 403s on the nested route

- **Severity:** ⚪ low
- **Class:** frontend/backend permission-path mismatch
- **Verdict:** CONFIRMED (with a corrected root cause)
- **Verified against:** branch `0.2.6` @ `a316357a` (source review, read-only)
- **Source:** `src/http/rest_routes.cr:475-489`, `src/rbac/enforcer_support.cr:90-118`, `src/rbac/permission.cr:139-151`, `frontend/src/lib/components/primitives/data/CollectionViewStarter.svelte:27`, `frontend/src/lib/permissions.svelte.ts:171-203`, `spec/integration/collection_view_spec.cr:436-447`

## Reported problem

A role with `create core.CollectionView` scope `["$mine"]`, held by a non-admin, gets `403 Forbidden` on `POST /Api/core/DocType/<dom>.<Doc>/collection_view` with a personal `owner_id`. Admin-created personal views work. So personal views are admin-only in practice, and the scoped-create door does not open on the nested route.

## Verification

The `403` is real, but the root cause is a path mismatch, not the scope grammar.

The nested create authorizes on the composition path `["DocType", "CollectionView"]` (`src/http/rest_routes.cr:488`). `dispatch_action` resolves a definition-plane child on that full path (`src/rbac/enforcer_support.cr:95-96`). `Permission#matches_path?` (`src/rbac/permission.cr:150`) requires the permission path to be a prefix of the target path, so a bare `["CollectionView"]` does not match `["DocType", "CollectionView"]` → `Denied` → `403`.

The frontend checks the bare path: `CollectionViewStarter.svelte:27` uses `can('core.CollectionView', 'create')`, and `canInManifest` (`frontend/src/lib/permissions.svelte.ts:181`) matches the exact key `core.CollectionView`. So the frontend advertises a create the backend refuses.

## Assessment

Real defect, but the report's framing is imprecise. The scoped-create door DOES open on the nested route for a role with the composition path — the integration spec proves it: a `$mine` create with path `["DocType", "CollectionView"]` answers `201` and force-binds `owner_id` (`spec/integration/collection_view_spec.cr:436-447`). The backend behavior is documented (`doc/backend/collection-view.md:40-41`). The defect is the frontend/backend path mismatch: the frontend checks the bare path, the backend requires the composition path. Low severity — the backend fails closed, and the operator sees a `403`.

## Next action

Align the frontend check with the composition path (`can('core.DocType.CollectionView', 'create')`), or make the backend accept the bare path for definition-plane children. Keep the two sides on one rule.
