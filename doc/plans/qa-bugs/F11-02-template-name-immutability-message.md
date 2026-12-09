# F11-02 — Name-immutability message names the submitted name

- **Severity:** low
- **Class:** misleading error message (re-observation)
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.7` @ `4c3c7666` (source review, read-only; QA run at `b3ed86c4`)
- **Source:** `data/seeds/iam.RoleTemplate/script.lua:9-21, src/document/script_context/update.cr:12-32, src/document/update.cr:1047-1071`

## Reported problem

Re-observation (original in the external QA repo `findings/INDEX.md`, 2026-12-07 F11 run): "name-immutability refusal names the NEW name, not the current one — original stands."

## Verification

The refusal lives in the doctype's update hook. Any patch that carries `name` calls `ctx.error` with a message that interpolates `ctx.root.name` (`data/seeds/iam.RoleTemplate/script.lua:15-21`):

```lua
ctx.error("'name' is immutable after creation — the template id is iam.RoleTemplate." ..
  tostring(ctx.root and ctx.root.name or "<unknown>") ..
  "; recreate the template under the new name")
```

In an update hook, `ctx.root` is the merged document: "the current content with the patch applied" (`src/document/script_context/update.cr:14-20`, `:27-31`). A rename patch sets `name` to the new value, so `ctx.root.name` is the submitted (new) name.

The refusal surfaces as 422 "Script validation failed" with the Lua message as a detail line (`src/document/update.cr:1065-1071`).

With a rename from `sales` to `sales2`, the message reads: "'name' is immutable after creation — the template id is iam.RoleTemplate.sales2; recreate the template under the new name". The real id stays `iam.RoleTemplate.sales` — the id is the named form `{domain}.{doc_type}.{name}` built from the stored name (`src/document/create.cr:757-774`). The message names a template that does not exist.

The frontend has no rename path: the editor shows the name as static text (`frontend/src/lib/components/features/admin/TemplateEditor.svelte:246`) and its save body carries no `name` (`frontend/src/routes/Configure/access/templates/+page.svelte:237-242`). The refusal is reachable through a direct PATCH (or a bundle). Wherever the `DataSourceError` renders, the wrong name appears in the details.

## Veracity

CONFIRMED. The behaviour matches the source: the message prints `ctx.root.name`, which is the post-merge (new) name, in the slot that claims to show the template id. The report's root cause is exact.

## How to repeat

1. ⇄ Create a template named `sales`, or use an existing one.
2. ⇄ `PATCH /Api/iam/RoleTemplate/iam.RoleTemplate.sales` with body `{"name":"sales2"}`.
3. ⇄ The response is 422, message "Script validation failed", details: `"'name' is immutable after creation — the template id is iam.RoleTemplate.sales2; recreate the template under the new name"`. The detail names the submitted name, not the template that was refused.

## Fix options

1. **Name the real template.** The hook can read `ctx.doc_id` — the update context passes it (`src/document/update.cr:1047-1048`), and `setup_ctx` sets `ctx["doc_id"]` when present (`src/document/script_context/base.cr:317-327`). Print the id from `ctx.doc_id`, with a generic fallback when absent, instead of `ctx.root.name`. One Lua line plus a spec update. Trade-off: none of substance; message-only change, no data impact.
2. **Generic message with no name.** "'name' is immutable after creation; recreate the template under the new name". Trade-off: loses the id echo; immune to context-shape surprises.
3. **Frontend pre-validation.** Refuse the rename in the UI before submit. Trade-off: the backend message stays wrong for API and bundle callers, and two enforcement points must stay in sync.

**Recommendation:** Option 1 — `ctx.doc_id` already carries the true id, so the fix is one Lua line and the message names the entity it refuses.
