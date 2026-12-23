# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"
require "../../src/jobs/handler"
require "../../src/import_export/caller_context"

# `ImportExport::CallerContext` — the enqueue-time → execution-time
# caller rebuild shared by the document and domain import/export jobs.
#
# Contract: a job payload's `role_id` must be the
# QUALIFIED `iam.Roles` projection id — the exact form
# `IAM::Helpers.find_role_content` resolves. The HTTP payload builders
# stamp through `CallerContext.role_reference`, because
# `ActiveRole#role_id` carries the role's own `name` field, not the
# reference. A bare name in the payload fails the execution-time lookup
# with "Import/export role X no longer exists".
# Creates one active `app.App` projection with a single required `read`
# grant on *target* — the minimal live app fixture execution-time
# revalidation reads.
private def impex_app(db : DB::Connection, app_id : String, target : String) : Nil
  content = JSON::Any.new({
    "slug"   => JSON::Any.new(app_id),
    "name"   => JSON::Any.new("Caller Context App"),
    "status" => JSON::Any.new("active"),
    "grants" => JSON::Any.new([
      JSON::Any.new({
        "target"  => JSON::Any.new(target),
        "actions" => JSON::Any.new([
          JSON::Any.new({
            "name"     => JSON::Any.new("read"),
            "required" => JSON::Any.new(true),
          }),
        ]),
      }),
    ]),
  })
  Facet::Mutation::Client.create(db, "app", "App", doc_id: app_id, content: content.to_json, actioner_id: "system")
end

private def impex_caller(
  account_id : String,
  role_id : String,
  app_id : String? = nil,
  api_key_id : String? = nil,
) : Facet::ImportExport::CallerContext::Caller
  Facet::ImportExport::CallerContext::Caller.new(
    account_id: account_id,
    role_id: role_id,
    app_id: app_id,
    api_key_id: api_key_id,
  )
end

describe Facet::ImportExport::CallerContext do
  before_each do
    Facet::Config.reset!
    Facet::Config.instance
    register_seed_currencies
  end

  it "role_reference builds the qualified form and rebuild resolves the round trip", tags: "db" do
    # role_reference builds the qualified form from an ActiveRole built the AuthHandler way
    with_db do |db|
      # Seed the role the production way: doc_id is the qualified
      # reference (`iam.Roles.<name>`), content.name the bare name.
      Facet::Mutation::Client.create(
        db, "iam", "Roles",
        doc_id: "iam.Roles.impex_ref_role",
        content: %({"name": "impex_ref_role", "visible_tags": ["default"], "permissions": []}),
        actioner_id: "system",
      ).should be_a(String)

      # Build the ActiveRole exactly as AuthHandler does: resolve the
      # role content by the qualified reference, then parse it.
      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.impex_ref_role").not_nil!
      auth = Facet::RBAC::AuthContext.authenticated(
        "impex_ref_owner",
        Facet::RBAC::ActiveRole.from_projection_content(role_content),
      )

      # ActiveRole#role_id is the bare name; the payload reference is not.
      auth.principal.as(Facet::RBAC::Principal::Real).active_role.role_id.should eq("impex_ref_role")
      Facet::ImportExport::CallerContext.role_reference(auth)
        .should eq("iam.Roles.impex_ref_role")
    end

    reset_caller_context_scenario!

    # rebuild resolves a context from the role_reference round trip
    with_db do |db|
      Facet::Mutation::Client.create(
        db, "iam", "Roles",
        doc_id: "iam.Roles.impex_ref_roundtrip",
        content: %({"name": "impex_ref_roundtrip", "visible_tags": ["default"], "permissions": []}),
        actioner_id: "system",
      ).should be_a(String)
      create_account_projection(db, "impex_ref_owner", ["iam.Roles.impex_ref_roundtrip"])

      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.impex_ref_roundtrip").not_nil!
      auth = Facet::RBAC::AuthContext.authenticated(
        "impex_ref_owner",
        Facet::RBAC::ActiveRole.from_projection_content(role_content),
      )

      reference = Facet::ImportExport::CallerContext.role_reference(auth).not_nil!
      caller = Facet::ImportExport::CallerContext::Caller.new(
        account_id: "impex_ref_owner",
        role_id: reference,
        app_id: nil,
        api_key_id: nil,
      )
      rebuilt = Facet::ImportExport::CallerContext.rebuild(db, caller)
      rebuilt.account_id.should eq("impex_ref_owner")
      rebuilt.principal.as(Facet::RBAC::Principal::Real).active_role.role_id
        .should eq("impex_ref_roundtrip")
    end
  end

  it "role_reference answers nil for a system principal" do
    Facet::ImportExport::CallerContext.role_reference(Facet::RBAC::AuthContext.system)
      .should be_nil
  end

  describe "role-less payload", tags: "db" do
    it "rebuilds the system account and fails closed for non-system callers" do
      # rebuilds into the system context for the system account
      with_db do |db|
        caller = Facet::ImportExport::CallerContext::Caller.new(
          account_id: "system",
          role_id: nil,
          app_id: nil,
          api_key_id: nil,
        )
        rebuilt = Facet::ImportExport::CallerContext.rebuild(db, caller)
        rebuilt.system?.should be_true
        rebuilt.account_id.should eq("system")
      end

      reset_caller_context_scenario!

      # fails closed for a real account with no role, app, or API key
      with_db do |db|
        caller = Facet::ImportExport::CallerContext::Caller.new(
          account_id: "impex_non_system",
          role_id: nil,
          app_id: nil,
          api_key_id: nil,
        )
        expect_raises(Facet::Jobs::JobError, /carries no role id/) do
          Facet::ImportExport::CallerContext.rebuild(db, caller)
        end
        Facet::ImportExport::CallerContext.rebuild_or_nil(db, caller).should be_nil
      end

      reset_caller_context_scenario!

      # fails closed for a system-prefixed account that is not the system principal
      with_db do |db|
        caller = Facet::ImportExport::CallerContext::Caller.new(
          account_id: "system:assistant",
          role_id: nil,
          app_id: nil,
          api_key_id: nil,
        )
        expect_raises(Facet::Jobs::JobError, /carries no role id/) do
          Facet::ImportExport::CallerContext.rebuild(db, caller)
        end
      end
    end
  end

  describe "live revalidation", tags: "db" do
    it "rebuilds live contexts and refuses stale account, role, key and app state" do
      # rebuilds live role, API-key, and app-scoped contexts
      with_db do |db|
        role_id = create_test_role(db, "impex_live_role", [permission_json("read", "crm.Contact")], 20, ["api"])
        create_account_projection(db, "impex_live_owner", [role_id])

        role_auth = Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_live_owner", role_id))
        role_auth.account_id.should eq("impex_live_owner")

        key = Facet::IAM::ApiKey.generate(db, "impex_live_owner", role_id, "job key")
        key_auth = Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_live_owner", role_id, api_key_id: key.id))
        key_auth.api_key_id.should eq(key.id)

        app_id = "impex_live_app"
        impex_app(db, app_id, "crm.Contact")
        app_auth = Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_live_owner", role_id, app_id: app_id))
        app_auth.app_id.should eq(app_id)
        app_auth.app_scoped?.should be_true
      end

      reset_caller_context_scenario!

      # refuses an account that is no longer active
      with_db do |db|
        role_id = create_test_role(db, "impex_inactive_role", [] of JSON::Any)
        create_account_projection(db, "impex_inactive_owner", [role_id])
        db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) WHERE id = $1",
          "impex_inactive_owner", "suspended")

        expect_raises(Facet::Jobs::JobError, /not active/) do
          Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_inactive_owner", role_id))
        end
      end

      reset_caller_context_scenario!

      # refuses a role no longer assigned to the account
      with_db do |db|
        role_id = create_test_role(db, "impex_unassigned_role", [] of JSON::Any)
        create_account_projection(db, "impex_unassigned_owner", [role_id])
        db.exec("UPDATE projections SET content = jsonb_set(content, '{roles}', '[]'::jsonb) WHERE id = $1",
          "impex_unassigned_owner")

        expect_raises(Facet::Jobs::JobError, /no longer assigned/) do
          Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_unassigned_owner", role_id))
        end
      end

      reset_caller_context_scenario!

      # refuses a role projection that no longer exists
      with_db do |db|
        role_id = create_test_role(db, "impex_deleted_role", [] of JSON::Any)
        create_account_projection(db, "impex_deleted_owner", [role_id])
        db.exec("UPDATE projections SET deleted_at = now() WHERE id = $1", role_id)

        expect_raises(Facet::Jobs::JobError, /no longer exists/) do
          Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_deleted_owner", role_id))
        end
      end

      reset_caller_context_scenario!

      # refuses a revoked API key
      with_db do |db|
        role_id = create_test_role(db, "impex_key_role", [permission_json("read", "crm.Contact")], 20, ["api"])
        create_account_projection(db, "impex_key_owner", [role_id])
        key = Facet::IAM::ApiKey.generate(db, "impex_key_owner", role_id, "job key")
        Facet::IAM::ApiKey.revoke(db, "impex_key_owner", key.id).should be_true

        expect_raises(Facet::Jobs::JobError, /API key .* no longer valid/) do
          Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_key_owner", role_id, api_key_id: key.id))
        end
      end

      reset_caller_context_scenario!

      # refuses a disabled app and a grant that no longer covers the role
      with_db do |db|
        role_id = create_test_role(db, "impex_app_role", [permission_json("read", "crm.Contact")], 20, ["api"])
        create_account_projection(db, "impex_app_owner", [role_id])
        app_id = "impex_disabled_app"
        impex_app(db, app_id, "crm.Contact")

        Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_app_owner", role_id, app_id: app_id))
          .app_id.should eq(app_id)

        db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) WHERE id = $1",
          app_id, "disabled")
        expect_raises(Facet::Jobs::JobError, /app grant for #{app_id} no longer resolvable/) do
          Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_app_owner", role_id, app_id: app_id))
        end

        db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', to_jsonb($2::text)) WHERE id = $1",
          app_id, "active")
        db.exec("UPDATE projections SET content = jsonb_set(content, '{permissions}', '[]'::jsonb) WHERE id = $1", role_id)
        expect_raises(Facet::Jobs::JobError, /app grant for #{app_id} no longer resolvable/) do
          Facet::ImportExport::CallerContext.rebuild(db, impex_caller("impex_app_owner", role_id, app_id: app_id))
        end
      end
    end
  end
end

# Re-establishes the per-example database and cache contract between
# inlined scenarios.
private def reset_caller_context_scenario! : Nil
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end
