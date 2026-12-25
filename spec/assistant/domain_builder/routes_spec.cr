# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "../../../src/assistant/domain_builder/routes"
require "../../../src/rbac/auth_context"

private def builder_auth_with(
  account_id : String,
  permissions : Array({String, String}),
) : Facet::RBAC::AuthContext
  perms = permissions.map do |(action, on)|
    domain, doctype = on.split(".", 2)
    Facet::RBAC::Permission.new(action: action, domain: domain, path: [doctype])
  end
  role = Facet::RBAC::ActiveRole.new(
    role_id: "iam.Roles.test_builder",
    visible_tags: Set{"default"},
    permissions: perms,
  )
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

describe Facet::Assistant::DomainBuilder::Routes do
  describe ".authorized_for_draft?" do
    it "admits principals holding both create grants and the system bypass, denies missing grants and anonymous", tags: "db" do
      # admits a real principal holding create on core.Domain and core.DocType
      ctx = builder_auth_with("acct_builder", [
        {"create", "core.Domain"},
        {"create", "core.DocType"},
      ])

      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(ctx, "_draft").should be_true

      # denies a real principal missing either create permission
      missing_doctype = builder_auth_with("acct_builder", [{"create", "core.Domain"}])
      missing_domain = builder_auth_with("acct_builder", [{"create", "core.DocType"}])
      no_permissions = builder_auth_with("acct_builder", [] of {String, String})

      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(missing_doctype, "_draft").should be_false
      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(missing_domain, "_draft").should be_false
      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(no_permissions, "_draft").should be_false

      # admits the system bypass
      system_ctx = Facet::RBAC::AuthContext.system
      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(system_ctx, "_draft").should be_true

      # denies the anonymous principal
      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(Facet::RBAC::AuthContext.denied, "_draft").should be_false
    end

    it "admits a preview capability bound to the draft and denies another draft" do
      ctx = Facet::RBAC::AuthContext.preview("acct_preview", "_draft")

      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(ctx, "_draft").should be_true
      Facet::Assistant::DomainBuilder::Routes.authorized_for_draft?(ctx, "_other").should be_false
    end
  end
end
