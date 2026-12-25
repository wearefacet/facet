# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/document"
require "../../src/iam"
require "../../src/iam/account_field_guard"
require "../../src/rbac"
require "../../src/doctype"

# `IAM::AccountFieldGuard` — the `iam.Account` security-control field guard.
#
# `mfa_enabled`, `service_account`, `federated_identities`, and
# `must_change_pw` are owned by the dedicated credential routes (MFA
# setup/verify/disable) and the OIDC / invite / change-password flows.
# Non-system document writes must refuse them (422), while `status`
# and `roles` remain editable by privileged callers through the normal
# authority ceiling.
describe "IAM::AccountFieldGuard", tags: "db" do
  before_each do
    with_db do |db|
      %w[core.DocType core.Domain iam.Account].each do |dir|
        domain, doctype = dir.split(".", 2)
        Facet::Doctype::Seed.ensure_doctype(db, domain, doctype)
      end
      ensure_seed_roles_with_dependencies(db)
      Facet::Doctype::DefinitionStore.cache.clear
    end
  end

  it "refuses protected fields on non-system update and create, and allows safe fields" do
    with_db do |db|
      create_test_role(db, "peer_admin",
        [oauth_perm("read", "*.*"), oauth_perm("update", "*.*"), oauth_perm("create", "iam.Account")],
        30)
      operator_id = create_test_account(db, email: "guard-operator@example.com",
        roles: ["iam.Roles.peer_admin"], default_role: "iam.Roles.peer_admin")
      target_id = create_test_account(db, email: "guard-target@example.com",
        roles: ["iam.Roles.peer_admin"], default_role: "iam.Roles.peer_admin")

      role_content = Facet::IAM::Helpers.find_role_content(db, "iam.Roles.peer_admin").not_nil!
      active_role = Facet::RBAC::ActiveRole.from_projection_content(role_content)
      auth = Facet::RBAC::AuthContext.authenticated(operator_id, active_role)

      # Protected fields are refused whether set or explicitly nulled.
      [
        %({"mfa_enabled": true}),
        %({"service_account": true}),
        %({"federated_identities": []}),
        %({"must_change_pw": true}),
        %({"mfa_enabled": null}),
      ].each do |patch|
        result = Facet::Document::Update.call(db, "iam", "Account", target_id, patch, auth)
        error = result.should be_a(Facet::ServiceError)
        error.status.should eq(422)
      end

      # The target account was not changed by any refused write.
      current = Facet::IAM::Helpers.find_account_by_id(db, target_id).not_nil!
      current[:mfa_enabled].should be_false
      current[:service_account].should be_false

      # Safe fields remain editable within the authority ceiling.
      rename = Facet::Document::Update.call(db, "iam", "Account", target_id,
        %({"name": "Renamed Peer"}), auth)
      rename.should be_a(Facet::Document::Update::Result)

      suspend = Facet::Document::Update.call(db, "iam", "Account", target_id,
        %({"status": "suspended"}), auth)
      suspend.should be_a(Facet::Document::Update::Result)

      # Create refuses the same protected fields.
      create_body = %({
        "email": "guard-new@example.com",
        "name": "Guard New",
        "status": "active",
        "roles": ["iam.Roles.peer_admin"],
        "default_role": "iam.Roles.peer_admin",
        "mfa_enabled": true
      })
      created = Facet::Document::Create.call(db, "iam", "Account", create_body, auth)
      create_error = created.should be_a(Facet::ServiceError)
      create_error.status.should eq(422)
    end
  end

  it "lets the system context and trusted credential writers change the protected fields" do
    with_db do |db|
      target_id = create_test_account(db, email: "guard-system@example.com")

      # Direct system document write (the OIDC / provisioning shape).
      system_update = Facet::Document::Update.call(db, "iam", "Account", target_id,
        %({"mfa_enabled": true}), Facet::RBAC::AuthContext.system)
      system_update.should be_a(Facet::Document::Update::Result)

      # AccountPatch runs under AuthContext.system — the MFA/login/reset shape.
      patch_result = Facet::IAM::AccountPatch.call(db, target_id,
        {"must_change_pw" => JSON::Any.new(true)})
      patch_result.should be_a(Facet::Document::Update::Result)

      # Transition guard used by rollback/restore: non-system denied, system
      # allowed.
      current = JSON.parse(%({"mfa_enabled": false, "name": "Peer"}))
      restored = JSON.parse(%({"mfa_enabled": true, "name": "Peer"}))
      active_role = Facet::RBAC::ActiveRole.new(
        role_id: "peer",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [] of Facet::RBAC::Permission,
        level: 30,
      )
      non_system = Facet::RBAC::AuthContext.authenticated("peer-account", active_role)
      denial = Facet::IAM::AccountFieldGuard.validate_change(current, restored, non_system)
      denial.should_not be_nil
      denial.not_nil!.status.should eq(422)
      Facet::IAM::AccountFieldGuard.validate_change(current, restored, Facet::RBAC::AuthContext.system).should be_nil
    end
  end
end
