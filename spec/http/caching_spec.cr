# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/caching"

# Unit coverage for the collection-ETag role fingerprint and the
# authorization component of the single-document validator. The HTTP-level
# behaviour (200/304 round-trips, cross-account isolation) is covered by
# `etag_spec.cr`; these examples pin the per-variant fingerprint format and
# the revocation-sensitive digest.
private def caching_spec_permission(action : String = "read", on : String = "identity.Person") : Facet::RBAC::Permission
  parts = on.split('.')
  Facet::RBAC::Permission.new(action: action, domain: parts[0], path: parts[1..])
end

private def caching_spec_role(
  permissions : Array(Facet::RBAC::Permission),
  tags : Set(String) = Set{"default"},
) : Facet::RBAC::ActiveRole
  Facet::RBAC::ActiveRole.new(role_id: "editor", visible_tags: tags, permissions: permissions)
end

private def caching_spec_context(
  permissions : Array(Facet::RBAC::Permission),
  tags : Set(String) = Set{"default"},
) : Facet::RBAC::AuthContext
  Facet::RBAC::AuthContext.authenticated("account_1", caching_spec_role(permissions, tags))
end

private def caching_spec_grant(
  actions : Set(String),
  permission : Facet::RBAC::Permission,
) : Facet::RBAC::EffectiveScope
  entry = Facet::RBAC::EffectiveScope::Entry.new(
    target: "identity.Person",
    domain: "identity",
    path: ["Person"],
    actions: actions,
    permissions: [permission],
  )
  Facet::RBAC::EffectiveScope.new([entry])
end

describe "HTTP::Caching.role_fingerprint" do
  it "fingerprints system, real and preview principals and changes with authorization inputs" do
    # fingerprints the system bypass as system:<account_id>
    Facet::HTTP::Caching.role_fingerprint(Facet::RBAC::AuthContext.system).should eq("system:system")

    # keeps an attributed system caller's account id
    ctx = Facet::RBAC::AuthContext.system("assistant-account")
    Facet::HTTP::Caching.role_fingerprint(ctx).should eq("system:assistant-account")

    # fingerprints a real principal with account, role, and authorization digest
    ctx = caching_spec_context([] of Facet::RBAC::Permission)
    fp = Facet::HTTP::Caching.role_fingerprint(ctx)
    fp.starts_with?("account_1:editor:").should be_true
    fp.split(':').size.should be >= 3

    # changes when effective permissions change under the same role id
    read_only = caching_spec_context([caching_spec_permission])
    read_update = caching_spec_context([caching_spec_permission, caching_spec_permission("update")])
    Facet::HTTP::Caching.role_fingerprint(read_only).should_not eq(Facet::HTTP::Caching.role_fingerprint(read_update))

    # changes when visible tags change under the same role id
    default_only = caching_spec_context([] of Facet::RBAC::Permission, Set{"default"})
    with_secret = caching_spec_context([] of Facet::RBAC::Permission, Set{"default", "secret"})
    Facet::HTTP::Caching.role_fingerprint(default_only).should_not eq(Facet::HTTP::Caching.role_fingerprint(with_secret))

    # changes when an app grant changes under the same role and app
    permission = caching_spec_permission
    role = caching_spec_role([permission])
    read_grant = caching_spec_grant(Set{"read"}, permission)
    write_grant = caching_spec_grant(Set{"read", "update"}, permission)
    read_ctx = Facet::RBAC::AuthContext.app_scoped("account_1", role, read_grant, "app_1")
    write_ctx = Facet::RBAC::AuthContext.app_scoped("account_1", role, write_grant, "app_1")
    Facet::HTTP::Caching.role_fingerprint(read_ctx).should_not eq(Facet::HTTP::Caching.role_fingerprint(write_ctx))

    # is stable regardless of permission order
    first = caching_spec_context([caching_spec_permission("read"), caching_spec_permission("update")])
    second = caching_spec_context([caching_spec_permission("update"), caching_spec_permission("read")])
    Facet::HTTP::Caching.role_fingerprint(first).should eq(Facet::HTTP::Caching.role_fingerprint(second))

    # fingerprints a preview principal as preview:<account_id>:<preview_domain>
    ctx = Facet::RBAC::AuthContext.preview("account_1", "_abc")
    Facet::HTTP::Caching.role_fingerprint(ctx).should eq("preview:account_1:_abc")

    # separates preview principals bound to different drafts
    a = Facet::HTTP::Caching.role_fingerprint(Facet::RBAC::AuthContext.preview("account_1", "_abc"))
    b = Facet::HTTP::Caching.role_fingerprint(Facet::RBAC::AuthContext.preview("account_1", "_def"))
    a.should_not eq(b)
  end
end

describe "HTTP::Caching.scope_fingerprint", tags: "db" do
  it "returns none for system and preview principals, is stable and changes with the organizational unit" do
    with_db do |db|
      # returns none for system and preview principals
      Facet::HTTP::Caching.scope_fingerprint(db, Facet::RBAC::AuthContext.system, "identity").should eq("none")
      preview = Facet::RBAC::AuthContext.preview("account_1", "_abc")
      Facet::HTTP::Caching.scope_fingerprint(db, preview, "identity").should eq("none")
    end

    with_db do |db|
      # is stable for the same live scope inputs
      ctx = Facet::RBAC::AuthContext.authenticated("account_1", caching_spec_role([caching_spec_permission]))
      first = Facet::HTTP::Caching.scope_fingerprint(db, ctx, "identity")
      second = Facet::HTTP::Caching.scope_fingerprint(db, ctx, "identity")
      first.should eq(second)
      first.should_not eq("none")
    end

    with_db do |db|
      # changes when the caller's organizational unit changes
      ensure_domain(db, "iam")
      ensure_iam_account(db, "scope_ou_account")
      ctx = Facet::RBAC::AuthContext.authenticated("scope_ou_account", caching_spec_role([caching_spec_permission]))

      before = Facet::HTTP::Caching.scope_fingerprint(db, ctx, "identity")
      result = Facet::Document::Update.call(
        db, "iam", "Account", "scope_ou_account",
        %({"organizational_unit": "/engineering/"}),
        Facet::RBAC::AuthContext.system,
      )
      result.should be_a(Facet::Document::Update::Result)
      after = Facet::HTTP::Caching.scope_fingerprint(db, ctx, "identity")

      after.should_not eq(before)
    end
  end
end

describe "HTTP::Caching.document_tag" do
  it "includes state, definition state and authorization, and reacts to authorization changes" do
    # includes the state, definition state, and effective authorization
    ctx = caching_spec_context([caching_spec_permission])
    tag = Facet::HTTP::Caching.document_tag("state_a", "def_a", ctx)
    tag.starts_with?("state_a:def_a:").should be_true
    tag.should contain(Facet::HTTP::Caching.role_fingerprint(ctx))

    # changes when effective authorization changes for the same document state
    before = caching_spec_context([caching_spec_permission])
    after = caching_spec_context([caching_spec_permission, caching_spec_permission("update")])
    tag_before = Facet::HTTP::Caching.document_tag("state_a", "def_a", before)
    tag_after = Facet::HTTP::Caching.document_tag("state_a", "def_a", after)
    tag_before.should_not eq(tag_after)

    # keeps the authorization component when the definition state is nil
    ctx = caching_spec_context([caching_spec_permission])
    tag = Facet::HTTP::Caching.document_tag("state_a", nil, ctx)
    tag.starts_with?("state_a:").should be_true
    tag.should contain(Facet::HTTP::Caching.role_fingerprint(ctx))
  end
end
