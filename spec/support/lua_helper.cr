# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Shared Lua script fixtures ──────────────────────────────────────────────
#
# Small doctype/action scripts reused across spec files. They exist once so
# a spec never copies the same Lua body. Defined here — `spec_helper` requires
# this file — so every spec file compiles standalone.

LUA_EMPTY_CREATE = <<-LUA
  local export = {}
  function export.create(ctx) end
  return export
LUA

LUA_CREATE_EMPTY_MIGRATION = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx) end
  return export
LUA

LUA_CREATE_EMPTY_PROMOTE = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.promote(ctx, args) end
  return export
LUA

LUA_MIGRATE_PRIORITY_OR_DEFAULT = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx)
    ctx.root.priority = ctx.root.priority or 'normal'
  end
  return export
LUA

LUA_MIGRATE_PRIORITY_LOW = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx)
    ctx.root.priority = 'low'
  end
  return export
LUA

LUA_MIGRATE_SET_TAGS = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx)
    ctx.root.metadata.tags = 'x'
  end
  return export
LUA

LUA_MIGRATE_TWO_STEPS = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx)
    ctx.root.priority = ctx.root.priority or 'normal'
  end
  function export.migrate_from_2(ctx)
    ctx.root.version_tag = 'v2-migrated'
  end
  return export
LUA

LUA_MIGRATE_RAISE_FAILED = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx)
    ctx.error('migration failed')
  end
  return export
LUA

LUA_MIGRATE_RAISE_BOOM = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.migrate_from_1(ctx)
    ctx.error('boom')
  end
  return export
LUA

LUA_PUBLISH_ARTIFACT_RETURN_ROOT = <<-LUA
  local export = {}
  function export.publish_artifact(ctx, args)
    return ctx.root
  end
  return export
LUA

LUA_VALIDATE_QUANTITY_AND_TITLE = <<-LUA
  local export = {}
  function export.create(ctx)
    if ctx.root.quantity <= 0 then
      ctx.error('quantity must be > 0')
    end
    if ctx.root.title == nil or ctx.root.title == '' then
      ctx.error('title is required')
    end
  end
  return export
LUA

LUA_UPDATE_BLOCK_ARCHIVED = <<-LUA
  local export = {}
  function export.update(ctx)
    if ctx.root.status == 'archived' then
      ctx.error('cannot update archived documents')
    end
  end
  return export
LUA

LUA_RECORD_VISIT_SCORE = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.record_visit(ctx, args)
    ctx.root.score = args.score
  end
  return export
LUA

LUA_BUMP_SCORE = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.bump(ctx, args)
    ctx.root.score = args.score
  end
  return export
LUA

LUA_APPROVE_STATUS = <<-LUA
  local export = {}
  function export.create(ctx) end
  function export.approve(ctx, args)
    ctx.root.status = "approved"
  end
  return export
LUA
