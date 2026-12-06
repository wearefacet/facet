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
    ctx.error("'name' is immutable after creation — the template id is iam.RoleTemplate." ..
      tostring(ctx.root and ctx.root.name or "<unknown>") ..
      "; recreate the template under the new name")
  end
end

return export
