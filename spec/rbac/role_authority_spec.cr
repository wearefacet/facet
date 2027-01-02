# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"
require "../../src/document/create"
require "../../src/document/update"
require "../../src/document/delete"

# RoleAuthority on CRUD (execution plan Phase 2): the elected active role is
# the caller authority on `iam.Account` and `iam.Roles` writes.

# Builds a Real auth context whose elected role carries the given level
# and permission lines (`"action|on"` strings).
private def authority_caller_ctx(level : Int32, perms : Array(String) = ["*|*.*"])
  lines = perms.map do |p|
    action, on = p.split("|", 2)
    %( {"action": "#{action}", "on": "#{on}"} )
  end
  role_content = %({"name": "caller_role", "level": #{level}, "visible_tags": {"*.*": ["default", "hr"]}, "connectivity": [], "permissions": [#{lines.join(", ")}]})
  role = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(role_content))
  Facet::RBAC::AuthContext.authenticated("caller-#{level}", role)
end

private def authority_create(db, domain, doctype, body, ctx)
  Facet::Document::Create.call(db, domain, doctype, body, ctx)
end

private def authority_update(db, domain, doctype, doc_id, body, ctx)
  Facet::Document::Update.call(db, domain, doctype, doc_id, body, ctx)
end

private def authority_delete(db, domain, doctype, doc_id, ctx)
  Facet::Document::Delete.call(db, domain, doctype, doc_id, ctx)
end

private def authority_create_account(db, email, roles, ctx, default_role = nil)
  body = {
    "email"        => email,
    "name"         => "Test",
    "roles"        => roles,
    "default_role" => default_role || roles.first?,
  }.to_json
  authority_create(db, "iam", "Account", body, ctx)
end

# Builds a Real caller whose elected role is `role_id` itself, so the
# previous role content and the caller role are the same baseline — the
# shape that turned the assistant budget into a one-way ratchet (B-372).
# `budget` overrides the stored value, mirroring a role that already sits
# at the locked budget.
private def authority_self_locked_ctx(db, account_id, role_id, budget : Int64)
  content = Facet::IAM::RoleStore.fetch(db, role_id).not_nil!
  role = Facet::RBAC::ActiveRole.from_projection_content(content)
  role = Facet::RBAC::ActiveRole.new(
    role_id: role.role_id, visible_tags: role.visible_tags,
    permissions: role.permissions, level: role.level,
    connectivity: role.connectivity, assistant_token_budget: budget,
  )
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

describe "RBAC::RoleAuthority on CRUD", tags: "db" do
  # ── iam.Account writes ──────────────────────────────────────────────

  it "enforces role authority on account and role CRUD, budget locks and template impact" do
    # denies self-assign admin to a lower-level caller
    with_db do |db|
      restore_seeded_baseline(db)
      # `read iam.Roles` is the B-356 reference-check requirement: assigning
      # a role references the role row, so the caller must be able to read
      # it. The authority rule under test is about the assigned role's
      # level, not the reference lookup.
      ctx = authority_caller_ctx(30, ["create|*.*", "update|*.*", "read|iam.Roles"])
      account = authority_create_account(db, "self-assign@example.test", ["iam.Roles.editor"], ctx)
      account.should be_a(Facet::Document::Create::Result)
      account_id = account.as(Facet::Document::Create::Result).projection.id

      result = authority_update(db, "iam", "Account", account_id, %({"roles": ["iam.Roles.admin"]}), ctx)
      expect_service_error(result, 403)
    end

    # denies minting a god role (permission widening + level)
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["create|*.*", "update|*.*"])

      result = authority_create(db, "iam", "Roles",
        %({"name": "god_role", "level": 100, "permissions": [{"action": "*", "on": "*.*"}]}), ctx)
      expect_service_error(result, 403)
    end

    # denies creating a standing admin account
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["create|*.*", "update|*.*"])
      result = authority_create_account(db, "standing-admin@example.test", ["iam.Roles.admin"], ctx)
      expect_service_error(result, 403)
    end

    # denies patching iam.Roles.admin.level from 100 to 30 (target protection first)
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*"])
      result = authority_update(db, "iam", "Roles", "iam.Roles.admin", %({"level": 30}), ctx)
      expect_service_error(result, 403)
    end

    # denies updating or deleting a higher-level role, including a narrowing-only patch
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*", "delete|*.*"])

      narrowing = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"description": "narrower description only"}), ctx)
      expect_service_error(narrowing, 403)

      deleted = authority_delete(db, "iam", "Roles", "iam.Roles.admin", ctx)
      expect_service_error(deleted, 403)
    end

    # denies update, suspend, and delete of a higher-ceiling account
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*", "delete|*.*"])
      # The higher-ceiling account exists (created by System).
      admin_ctx = Facet::RBAC::AuthContext.system
      target = authority_create_account(db, "high@example.test", ["iam.Roles.admin"], admin_ctx)
      target_id = target.as(Facet::Document::Create::Result).projection.id

      suspend = authority_update(db, "iam", "Account", target_id, %({"status": "suspended"}), ctx)
      expect_service_error(suspend, 403)

      deleted = authority_delete(db, "iam", "Account", target_id, ctx)
      expect_service_error(deleted, 403)
    end

    # denies a cosmetic edit of a higher-ceiling account
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*"])
      admin_ctx = Facet::RBAC::AuthContext.system
      target = authority_create_account(db, "cosmetic@example.test", ["iam.Roles.admin"], admin_ctx)
      target_id = target.as(Facet::Document::Create::Result).projection.id

      result = authority_update(db, "iam", "Account", target_id, %({"name": "Just Renaming"}), ctx)
      expect_service_error(result, 403)
    end

    # allows account and role edits at or below the caller level
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["create|*.*", "update|*.*", "delete|*.*", "read|*.*"])

      # A lower-level account edit.
      target = authority_create_account(db, "below@example.test", ["iam.Roles.viewer"], ctx)
      target.should be_a(Facet::Document::Create::Result)
      target_id = target.as(Facet::Document::Create::Result).projection.id
      updated = authority_update(db, "iam", "Account", target_id, %({"name": "Renamed"}), ctx)
      updated.should be_a(Facet::Document::Update::Result)

      # A narrowing role edit on a role at the caller's own level.
      role = authority_create(db, "iam", "Roles",
        %({"name": "narrow_me", "level": 30, "permissions": [{"action": "read", "on": "crm.Project"}, {"action": "update", "on": "crm.Project"}]}), ctx)
      role.should be_a(Facet::Document::Create::Result)
      narrowed = authority_update(db, "iam", "Roles", "iam.Roles.narrow_me",
        %({"permissions": [{"action": "read", "on": "crm.Project"}]}), ctx)
      narrowed.should be_a(Facet::Document::Update::Result)
    end

    # allows same-level lateral assignment deliberately
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      # The caller assigns a role at the same level even though the
      # caller's own permission set is a bare wildcard write line —
      # lateral assignment is content-blind by decision. `read iam.Roles`
      # satisfies the B-356 reference check on the assigned role.
      ctx = authority_caller_ctx(30, ["create|*.*", "update|*.*", "read|iam.Roles"])
      target = authority_create_account(db, "lateral@example.test", ["iam.Roles.editor"], ctx)
      target.should be_a(Facet::Document::Create::Result)
      target_id = target.as(Facet::Document::Create::Result).projection.id

      result = authority_update(db, "iam", "Account", target_id, %({"roles": ["iam.Roles.editor", "iam.Roles.viewer"]}), ctx)
      result.should be_a(Facet::Document::Update::Result)
    end

    # denies a final default_role outside the final roles array
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["create|*.*"])
      result = authority_create_account(db, "dangling-default@example.test",
        ["iam.Roles.viewer"], ctx, default_role: "iam.Roles.editor")
      err = expect_service_error(result, 403)
      err.details.try(&.any?(&.message.includes?("default_role"))).should be_true
    end

    # denies dangling or deleted role references
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["create|*.*"])
      result = authority_create_account(db, "dangling@example.test", ["iam.Roles.does_not_exist"], ctx)
      expect_service_error(result, 403)

      # A deleted role reference denies too: delete the viewer role (as
      # System), then create an account pointing at it.
      authority_delete(db, "iam", "Roles", "iam.Roles.viewer", Facet::RBAC::AuthContext.system)
      result2 = authority_create_account(db, "deleted-ref@example.test", ["iam.Roles.viewer"], ctx)
      expect_service_error(result2, 403)
    end

    # checks assigned accounts beyond the first list page before deleting a role
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      Facet::Document::List::MAX_ITEMS.times do |i|
        Facet::Mutation::Client.create(
          db, "iam", "Account",
          doc_id: "a-filler-#{i.to_s.rjust(4, '0')}",
          content: %({"email":"filler-#{i}@example.test","roles":[]}),
          actioner_id: "system",
        )
      end
      Facet::Mutation::Client.create(
        db, "iam", "Account",
        doc_id: "zz-assigned",
        content: %({"email":"assigned@example.test","roles":["iam.Roles.viewer"]}),
        actioner_id: "system",
      )

      result = authority_delete(db, "iam", "Roles", "iam.Roles.viewer", Facet::RBAC::AuthContext.system)
      error = expect_service_error(result)
      error.details.try(&.any?(&.message.includes?("role is still assigned"))).should be_true
      db.query_one?("SELECT 1 FROM projections WHERE id = $1 AND deleted_at IS NULL", "iam.Roles.viewer", as: Int32).should_not be_nil
    end

    # allows a role update that only narrows existing power when the target is not above the caller
    # ── iam.Roles power rules ──────────────────────────────────────────────
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*"])
      # viewer is level 20 — at or below the caller. Narrowing its read
      # line (implied by its previous line) passes.
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"permissions": [{"action": "read", "on": "core.Currency"}]}), ctx)
      result.should be_a(Facet::Document::Update::Result)
    end

    # denies visible-tag widening outside previous plus caller tags
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*"])
      # viewer carries [default]; the caller carries [default, hr]. The
      # "finance" tag is in neither union → denied.
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"visible_tags": {"*.*": ["default", "finance"]}}), ctx)
      err = expect_service_error(result, 403)
      # The denial names the tag union rule, not a bare authority refusal —
      # the roles UI surfaces the field to the operator through it.
      err.details.try(&.any?(&.message.includes?("visible_tags"))).should be_true
    end

    # allows any tag when the caller holds the wildcard tag
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      # Same shape as the denial above, but the caller's visible_tags
      # carry the wildcard: the union contains everything, so the write
      # lands (the admin escape hatch in tag_errors).
      role_content = %({"name": "wildcard_caller", "level": 30, "visible_tags": {"*.*": ["*"]}, "permissions": [{"action": "update", "on": "*.*"}]})
      role = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(role_content))
      ctx = Facet::RBAC::AuthContext.authenticated("wildcard-caller", role)
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"visible_tags": {"*.*": ["default", "finance"]}}), ctx)
      result.should be_a(Facet::Document::Update::Result)
    end

    # allows tag narrowing within the previous plus caller union
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*"])
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"visible_tags": {"*.*": ["default", "hr"]}}), ctx)
      result.should be_a(Facet::Document::Update::Result)
    end

    # denies connectivity widening without an enabling baseline
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      # The fixture viewer carries all four channels, so the containment
      # baseline already enables assistant. Narrow the target to
      # browser-only via a System write first, then the Real caller (whose
      # elected role carries no channels) cannot widen it into any
      # channel.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.viewer",
        %({"connectivity": []}), Facet::RBAC::AuthContext.system)

      ctx = authority_caller_ctx(30, ["update|*.*"])
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"connectivity": ["mcp", "webhook", "api", "assistant"]}), ctx)
      expect_service_error(result, 403)
    end

    # denies a budget above the enabling baseline even when access is enabled on both sides
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      # Caller: assistant-enabled with a 100-token budget. The target starts
      # assistant-enabled with a 500 budget (a System write) — a numeric
      # baseline, not the unlimited one the fixture carries.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.viewer",
        %({"connectivity": ["assistant"], "assistant_token_budget": 500}), Facet::RBAC::AuthContext.system)

      role_content = %({"name": "budget_caller", "level": 30, "connectivity": ["assistant"], "assistant_token_budget": 100, "visible_tags": {"*.*": ["default"]}, "permissions": [{"action": "update", "on": "*.*"}]})
      role = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(role_content))
      ctx = Facet::RBAC::AuthContext.authenticated("budget-caller", role)

      # Above every baseline (caller 100, previous 500): denied.
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 501}), ctx)
      expect_service_error(result, 403)

      # Within both baselines: allowed.
      ok = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 100}), ctx)
      ok.should be_a(Facet::Document::Update::Result)
    end

    # does not merge access from one baseline with an inert unlimited budget from another
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      # Caller: enabled, unlimited budget. Previous viewer: disabled.
      # A resulting enabled+unlimited write is implied by the caller alone
      # here — flip the shapes: caller disabled, previous enabled with 50.
      role_content = %({"name": "no_access_caller", "level": 30, "connectivity": [], "assistant_token_budget": null, "visible_tags": {"*.*": ["default"]}, "permissions": [{"action": "update", "on": "*.*"}]})
      role = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(role_content))
      ctx = Facet::RBAC::AuthContext.authenticated("no-access-caller", role)

      # First give viewer enabled+50 (System write), then the disabled-
      # access caller tries to raise the budget to unlimited: the previous
      # baseline (enabled, 50) covers access but not unlimited; the caller
      # baseline covers nothing. Denied.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.viewer",
        %({"connectivity": ["assistant"], "assistant_token_budget": 50}), Facet::RBAC::AuthContext.system)

      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": null}), ctx)
      expect_service_error(result, 403)
    end

    # denies an unrecognized role-power field change
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["update|*.*"])
      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"secret_power": "escalate"}), ctx)
      # Unknown fields fail at doctype validation (422) before the
      # authority boundary — either way the write is refused.
      expect_service_error(result, 422)
    end

    # denies an unknown field on role create for a Real caller
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["create|*.*"])
      result = authority_create(db, "iam", "Roles",
        %({"name": "mystery_role", "level": 10, "permissions": [], "hidden_power": true}), ctx)
      expect_service_error(result, 422)
    end

    # gives a caller holding admin and editor only viewer authority while viewer is elected
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      # The account holds both roles, but the elected active role is viewer
      # (level 20, read-only). Its authority for IAM writes is viewer's.
      account = authority_create_account(db, "dual@example.test", ["iam.Roles.admin"], Facet::RBAC::AuthContext.system)
      account_id = account.as(Facet::Document::Create::Result).projection.id

      viewer_content = %({"name": "viewer", "level": 20, "visible_tags": {"*.*": ["default"]}, "permissions": [{"action": "read", "on": "*.*", "except": ["core.SystemSettings", "iam.OIDCProvider"]}]})
      role = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(viewer_content))
      ctx = Facet::RBAC::AuthContext.authenticated(account_id, role)

      # No write permission at all → the row-level RBAC gate denies first.
      result = authority_update(db, "iam", "Account", account_id, %({"name": "X"}), ctx)
      expect_service_error(result, 403)

      # Even with the write grant, viewer's level (20) cannot assign admin.
      writer_content = %({"name": "viewer_writer", "level": 20, "visible_tags": {"*.*": ["default"]}, "permissions": [{"action": "update", "on": "*.*"}]})
      writer = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(writer_content))
      writer_ctx = Facet::RBAC::AuthContext.authenticated(account_id, writer)
      result2 = authority_update(db, "iam", "Account", account_id, %({"roles": ["iam.Roles.admin"]}), writer_ctx)
      expect_service_error(result2, 403)
    end

    # keeps System writes unchanged (OIDC JIT, invite, provisioning)
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      # A level-100 role and an admin account: ordinary System flows.
      role = authority_create(db, "iam", "Roles",
        %({"name": "sys_role", "level": 100, "permissions": [{"action": "read", "on": "hr.Employee"}]}), sys)
      role.should be_a(Facet::Document::Create::Result)

      account = authority_create_account(db, "sys-account@example.test", ["iam.Roles.admin"], sys)
      account.should be_a(Facet::Document::Create::Result)

      # System can lower the level too.
      lowered = authority_update(db, "iam", "Roles", "iam.Roles.sys_role", %({"level": 10}), sys)
      lowered.should be_a(Facet::Document::Update::Result)
    end

    # denies a Real write when the elected role carries no level (fail closed)
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      role_content = %({"name": "levelless", "visible_tags": {"*.*": ["default"]}, "permissions": [{"action": "update", "on": "*.*"}]})
      role = Facet::RBAC::ActiveRole.from_projection_content(JSON.parse(role_content))
      ctx = Facet::RBAC::AuthContext.authenticated("levelless-caller", role)

      result = authority_update(db, "iam", "Roles", "iam.Roles.viewer", %({"description": "x"}), ctx)
      expect_service_error(result, 403)
    end

    # lets a self-locked admin restore the budget its other roles imply
    # ── Assistant budget lock (B-372) ───────────────────────────────────
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      # The admin lowers its own role to 100 — the QA repro shape.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 100}), sys)

      # The account also holds viewer, which carries no budget (unlimited).
      account = authority_create_account(db, "locked@example.test", ["iam.Roles.admin", "iam.Roles.viewer"], sys)
      account_id = account.as(Facet::Document::Create::Result).projection.id

      ctx = authority_self_locked_ctx(db, account_id, "iam.Roles.admin", 100)

      # Above the locked value and above nothing else: still refused.
      # (viewer's fixture content carries no budget, so the widest other
      # baseline is unlimited — 5000 restores rather than widens.)
      above = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 5000}), ctx)
      above.should be_a(Facet::Document::Update::Result)

      # Clearing the budget restores what the other baseline implies.
      cleared = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": null}), ctx)
      cleared.should be_a(Facet::Document::Update::Result)
    end

    # refuses a raise or clear when the caller holds no wider other role
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      # viewer carries a 200 budget, admin locks itself at 100.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 200}), sys)
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 100}), sys)

      account = authority_create_account(db, "capped@example.test", ["iam.Roles.admin", "iam.Roles.viewer"], sys)
      account_id = account.as(Facet::Document::Create::Result).projection.id
      ctx = authority_self_locked_ctx(db, account_id, "iam.Roles.admin", 100)

      # The widest other baseline is 200 — 201 and unlimited both widen.
      above = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 201}), ctx)
      expect_service_error(above, 403)

      unlimited = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": null}), ctx)
      expect_service_error(unlimited, 403)

      # At the widest other baseline: restored.
      at_cap = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 200}), ctx)
      at_cap.should be_a(Facet::Document::Update::Result)
    end

    # lets a self-locked admin restore a budget another role already holds
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 5000}), sys)
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 100}), sys)

      account = authority_create_account(db, "restore@example.test", ["iam.Roles.admin", "iam.Roles.viewer"], sys)
      account_id = account.as(Facet::Document::Create::Result).projection.id
      ctx = authority_self_locked_ctx(db, account_id, "iam.Roles.admin", 100)

      restored = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 5000}), ctx)
      restored.should be_a(Facet::Document::Update::Result)
    end

    # lets a self-locked admin that holds no other role raise or clear the budget
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 100}), sys)

      account = authority_create_account(db, "solo@example.test", ["iam.Roles.admin"], sys)
      account_id = account.as(Facet::Document::Create::Result).projection.id
      ctx = authority_self_locked_ctx(db, account_id, "iam.Roles.admin", 100)

      # The target row is the caller's only role, so it is not its own
      # budget baseline: the raise and the clear both land (F08-02).
      above = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": 5000}), ctx)
      above.should be_a(Facet::Document::Update::Result)

      cleared = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"assistant_token_budget": null}), ctx)
      cleared.should be_a(Facet::Document::Update::Result)
    end

    # still refuses enabling the assistant channel on the caller's own role
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      # The caller's own role is browser-only; enabling the channel on it is
      # a widening, not a budget restore — the self-edit exclusion covers the
      # budget only.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.admin",
        %({"connectivity": []}), sys)

      account = authority_create_account(db, "solo-off@example.test", ["iam.Roles.admin"], sys)
      account_id = account.as(Facet::Document::Create::Result).projection.id
      ctx = authority_self_locked_ctx(db, account_id, "iam.Roles.admin", 100)

      result = authority_update(db, "iam", "Roles", "iam.Roles.admin",
        %({"connectivity": ["assistant"]}), ctx)
      expect_service_error(result, 403)
    end

    # does not extend the escape to a role outside the caller's own
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      # viewer starts enabled at 100; admin is the caller's elected role
      # with a 200 budget.
      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 100}), sys)

      account = authority_create_account(db, "other@example.test", ["iam.Roles.admin", "iam.Roles.viewer"], sys)
      account_id = account.as(Facet::Document::Create::Result).projection.id
      ctx = authority_self_locked_ctx(db, account_id, "iam.Roles.admin", 200)

      # The write targets viewer, so the caller's other roles never join in:
      # admin's 200 is the caller baseline and covers the raise.
      widened = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 200}), ctx)
      widened.should be_a(Facet::Document::Update::Result)

      # Above the caller baseline: refused — the escape is self-only, so the
      # caller's other role content adds nothing here.
      above = authority_update(db, "iam", "Roles", "iam.Roles.viewer",
        %({"assistant_token_budget": 201}), ctx)
      expect_service_error(above, 403)
    end

    # gates the template impact dry-run on the template ceiling
    # ── iam.RoleTemplate impact dry-run ──────────────────────────────────
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      authority_create(db, "iam", "RoleTemplate",
        %({"name": "sales_rep", "label": "sales_rep", "description": "concern sales_rep", "permissions": [{"action": "read", "on": "core.Domain"}], "visible_tags": {"*.*": ["default"]}}), sys
      ).should be_a(Facet::Document::Create::Result)
      authority_create(db, "iam", "Roles",
        %({"name": "senior_sales", "level": 60, "description": "role senior_sales", "template_refs": ["sales_rep"]}), sys
      ).should be_a(Facet::Document::Create::Result)

      # Below the ceiling: the same refusal the save produces.
      below = authority_caller_ctx(40, ["update|iam.RoleTemplate"])
      denial = Facet::RBAC::RoleAuthority.impact_denial(db, "sales_rep", below)
      err = expect_service_error(denial, 403)
      err.details.not_nil!.first.message.should eq(
        "template is referenced by a role at level 60, above the caller level (40)")

      # At the ceiling the preview goes through.
      at_ceiling = authority_caller_ctx(60, ["update|iam.RoleTemplate"])
      Facet::RBAC::RoleAuthority.impact_denial(db, "sales_rep", at_ceiling).should be_nil

      # The system bypass skips the gate exactly as the write plane does.
      Facet::RBAC::RoleAuthority.impact_denial(db, "sales_rep", sys).should be_nil
    end

    # lets the impact dry-run through when no composed role references the template
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      authority_create(db, "iam", "RoleTemplate",
        %({"name": "lonely", "label": "lonely", "description": "concern lonely", "permissions": [{"action": "read", "on": "core.Domain"}], "visible_tags": {"*.*": ["default"]}}), sys
      ).should be_a(Facet::Document::Create::Result)

      # An unreferenced template has ceiling 0 — any grant holder passes.
      low = authority_caller_ctx(10, ["update|iam.RoleTemplate"])
      Facet::RBAC::RoleAuthority.impact_denial(db, "lonely", low).should be_nil
    end

    # gates the impact dry-run on a qualified stored ref too
    reset_spec_state
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      authority_create(db, "iam", "RoleTemplate",
        %({"name": "sales_rep", "label": "sales_rep", "description": "concern sales_rep", "permissions": [{"action": "read", "on": "core.Domain"}], "visible_tags": {"*.*": ["default"]}}), sys
      ).should be_a(Facet::Document::Create::Result)
      # A ref is stored verbatim as the client sent it; a caller that
      # names the qualified document id stores that form.
      Facet::Mutation::Client.create(db, "iam", "Roles",
        doc_id: "iam.Roles.senior_qualified",
        content: %({"name": "senior_qualified", "level": 60, "template_refs": ["iam.RoleTemplate.sales_rep"]}),
        actioner_id: "system")

      below = authority_caller_ctx(40, ["update|iam.RoleTemplate"])
      denial = Facet::RBAC::RoleAuthority.impact_denial(db, "sales_rep", below)
      expect_service_error(denial, 403)
    end
  end

  it "protects the anonymous role above the top authority level" do
    with_db do |db|
      restore_seeded_baseline(db)
      editor = authority_caller_ctx(30, ["create|*.*", "update|*.*", "delete|*.*", "read|*.*"])

      # Update, delete, and action on the anonymous role are refused below
      # level 100, even for safe metadata and even though the role is level 0.
      updated = authority_update(db, "iam", "Roles", "iam.Roles.anonymous",
        %({"description": "editor rewrite"}), editor)
      err = expect_service_error(updated, 403)
      err.details.not_nil!.first.message.should contain("anonymous role")
      err.details.not_nil!.first.message.should contain("level 100")

      deleted = authority_delete(db, "iam", "Roles", "iam.Roles.anonymous", editor)
      expect_service_error(deleted, 403)

      anon = Facet::IAM::RoleStore.fetch(db, "iam.Roles.anonymous").not_nil!
      action = Facet::RBAC::RoleAuthority.authorize_transition(
        db, "action", "iam", "Roles", anon, nil, editor,
      )
      expect_service_error(action, 403)

      # A level-100 caller keeps the documented edit path.
      admin = authority_caller_ctx(100, ["*|*.*"])
      allowed = authority_update(db, "iam", "Roles", "iam.Roles.anonymous",
        %({"description": "public role"}), admin)
      allowed.should be_a(Facet::Document::Update::Result)

      # Re-create after delete is also gated: the role is not mintable again
      # below level 100.
      Facet::Mutation::Client.delete(db, "iam", "Roles", "iam.Roles.anonymous", actioner_id: "system")
      recreate = authority_create(db, "iam", "Roles",
        %({"name": "anonymous", "level": 0, "permissions": [{"action": "read", "on": "core.Currency"}]}), editor)
      expect_service_error(recreate, 403)

      recreated_by_admin = authority_create(db, "iam", "Roles",
        %({"name": "anonymous", "level": 0, "permissions": []}), admin)
      recreated_by_admin.should be_a(Facet::Document::Create::Result)
    end
  end

  it "raises the template ceiling when the anonymous role references the template" do
    with_db do |db|
      restore_seeded_baseline(db)
      sys = Facet::RBAC::AuthContext.system

      authority_create(db, "iam", "RoleTemplate",
        %({"name": "public_currency", "label": "Public currency", "description": "public read template", "permissions": [{"action": "read", "on": "core.Currency"}], "visible_tags": {"*.*": ["default"]}}), sys)
        .should be_a(Facet::Document::Create::Result)

      Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.anonymous",
        %({"template_refs": ["public_currency"]}), sys)
        .should be_a(Facet::Document::Update::Result)

      low = authority_caller_ctx(40, ["update|iam.RoleTemplate", "read|iam.Roles"])
      denial = Facet::RBAC::RoleAuthority.impact_denial(db, "public_currency", low)
      err = expect_service_error(denial, 403)
      err.details.not_nil!.first.message.should contain("level 100")

      template_update = authority_update(db, "iam", "RoleTemplate",
        "iam.RoleTemplate.public_currency", %({"description": "editor rewrite"}), low)
      expect_service_error(template_update, 403)

      at_top = authority_caller_ctx(100, ["update|iam.RoleTemplate", "read|iam.Roles"])
      Facet::RBAC::RoleAuthority.impact_denial(db, "public_currency", at_top).should be_nil
    end
  end
end

describe "RBAC::RoleAuthority.authorize_pinned_role", tags: "db" do
  it "allows a pinned role at or below the caller level whose lines the caller holds" do
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["*|*.*"])
      Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "iam.Roles.viewer", ctx).should be_nil
    end
  end

  it "denies a pinned role above the caller level" do
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(30, ["*|*.*"])
      denial = Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "iam.Roles.admin", ctx)
      err = expect_service_error(denial, 403)
      detail = err.details.not_nil!.first.message
      detail.should contain("pinned role 'iam.Roles.admin'")
      detail.should contain("level 100")
      detail.should contain("above the caller level")
    end
  end

  it "denies a pinned role with a permission line the caller does not hold" do
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(50, ["read|*.*"])
      denial = Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "iam.Roles.editor", ctx)
      err = expect_service_error(denial, 403)
      err.details.not_nil!.any?(&.message.includes?("is not implied by the caller's role")).should be_true
    end
  end

  it "denies a missing role and a malformed reference, and skips system and preview" do
    with_db do |db|
      restore_seeded_baseline(db)
      ctx = authority_caller_ctx(50, ["*|*.*"])

      missing = Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "iam.Roles.nope", ctx)
      expect_service_error(missing, 403)

      malformed = Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "viewer", ctx)
      expect_service_error(malformed, 403)

      system = Facet::RBAC::AuthContext.system
      Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "iam.Roles.admin", system).should be_nil

      preview = Facet::RBAC::AuthContext.preview("acct-1", "_draft")
      Facet::RBAC::RoleAuthority.authorize_pinned_role(db, "iam.Roles.admin", preview).should be_nil
    end
  end
end
