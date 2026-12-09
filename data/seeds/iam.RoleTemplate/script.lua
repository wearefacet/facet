-- iam.RoleTemplate lifecycle hooks.
-- Module pattern: returns a table of exported functions.
local export = {}

-- create: the schema validates the field shapes. Nothing extra to check.
function export.create(ctx)
end

-- update: the template `name` is the template's identity. The document id is
-- `iam.RoleTemplate.<name>` (the same named-id form the seeds and the portable
-- bundles use), and composed roles reference that id in their `template_refs`
-- array. Renaming would desync the id from the name, so any PATCH that
-- carries `name` is refused -- the same rule `iam.Roles` and `app.App` apply.
-- Recreate the template under the new name instead.
function export.update(ctx)
  if ctx.patch and ctx.patch.name ~= nil then
    -- `ctx.root` is the merged content, so `ctx.root.name` is the submitted
    -- (new) name and names a template that does not exist. `ctx.doc_id` is
    -- the stored id the PATCH targeted; the fallback keeps the message
    -- honest when the id is somehow absent.
    if ctx.doc_id then
      ctx.error("'name' is immutable after creation — the template id is " ..
        tostring(ctx.doc_id) ..
        "; recreate the template under the new name")
    else
      ctx.error("'name' is immutable after creation; recreate the template under the new name")
    end
  end
end

return export
