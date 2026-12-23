# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/document"
require "../../src/iam"
require "../support/oidc_helper"

# F05-N1 — the save-time cross-field rule between `auto_provision` and
# `domains`. The email branch is entered only for an allowlisted domain,
# so an empty allowlist makes auto-provisioning dead configuration. The
# create hook refuses the pair; the update hook refuses a save that
# touches either field when the merged state would carry it.
private def ensure_oidc_provider_doctypes(db) : Nil
  %w[core.DocType core.Domain iam.Account iam.Roles iam.OIDCProvider].each do |dir|
    domain, doctype = dir.split(".", 2)
    Facet::Doctype::Seed.ensure_doctype_definition(db, domain, doctype)
  end
  Facet::Doctype::DefinitionStore.cache.clear
end

# Creates one provider through the real pipeline. The secret stages
# out-of-band, so the create reaches the Lua hook under test.
private def create_oidc_provider(
  db,
  name : String,
  domains : Array(String),
  auto_provision : Bool,
) : Facet::Document::Create::Result | Facet::ServiceError
  handle = "sh_" + Facet::Util::ScriptHelpers.ulid
  payload = Facet::Secrets::Codec.seal("pipeline-secret",
    Facet::Secrets::Staging.doc_ref(handle), "client_secret")
  Facet::Secrets::Staging.insert(db, "sealed", payload, "iam", "OIDCProvider",
    "client_secret", "system", handle: handle)
  content = JSON.parse(oidc_provider_content(name: name, domains: domains,
    auto_provision: auto_provision))
  content.as_h["client_secret"] = JSON::Any.new(handle)
  Facet::Document::Create.call(db, "iam", "OIDCProvider", content.to_json,
    Facet::RBAC::AuthContext.system)
end

describe "iam.OIDCProvider auto_provision / domains coupling", tags: "db" do
  before_each do
    with_db do |db|
      ensure_oidc_provider_doctypes(db)
      seed_test_roles(db)
    end
  end

  it "refuses auto_provision with an empty domains list on create" do
    with_db do |db|
      result = create_oidc_provider(db, "dead-jit", [] of String, true)
      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.details.try(&.any?(&.message.includes?("auto_provision requires at least one email domain"))).should be_true
    end
  end

  it "accepts auto_provision with a non-empty domains list" do
    with_db do |db|
      result = create_oidc_provider(db, "live-jit", ["example.test"], true)
      result.should be_a(Facet::Document::Create::Result)
    end
  end

  it "accepts an empty domains list when auto_provision is off" do
    with_db do |db|
      result = create_oidc_provider(db, "link-only", [] of String, false)
      result.should be_a(Facet::Document::Create::Result)
    end
  end

  it "refuses an update that turns auto_provision on with an empty allowlist" do
    with_db do |db|
      doc_id = seed_oidc_provider(db, name: "link-only", domains: [] of String,
        auto_provision: false)
      result = Facet::Document::Update.call(db, "iam", "OIDCProvider", doc_id,
        %({"auto_provision": true}), Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
    end
  end

  it "refuses an update that empties the allowlist while auto_provision is on" do
    with_db do |db|
      doc_id = seed_oidc_provider(db, name: "live-jit", domains: ["example.test"],
        auto_provision: true)
      result = Facet::Document::Update.call(db, "iam", "OIDCProvider", doc_id,
        %({"domains": []}), Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
    end
  end

  it "leaves an unrelated update alone on a provider stored before the rule" do
    with_db do |db|
      # A provider stored before the rule can carry the dead pair. Write it
      # straight into the projection, then prove an unrelated save still
      # passes — the admin can toggle it or switch auto_provision off.
      doc_id = seed_oidc_provider(db, name: "legacy", domains: ["example.test"],
        auto_provision: true)
      db.exec("UPDATE projections SET content = jsonb_set(content, '{domains}', '[]'::jsonb) WHERE id = $1", doc_id)

      result = Facet::Document::Update.call(db, "iam", "OIDCProvider", doc_id,
        %({"enabled": false}), Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::Document::Update::Result)
    end
  end

  it "names the email-branch denial cause" do
    with_db do |db|
      seed_oidc_provider(db)
      provider = Facet::IAM::OIDC::Providers.find(db, "testidp").not_nil!

      missing = Facet::IAM::OIDC::Identity.resolve(db, provider,
        Facet::IAM::OIDC::Identity::Claims.new(sub: "s-missing", email: nil,
          email_verified: false, display_name: nil))
      missing.as(Facet::IAM::OIDC::Identity::Denied).reason.should contain("Email claim missing")

      unverified = Facet::IAM::OIDC::Identity.resolve(db, provider,
        Facet::IAM::OIDC::Identity::Claims.new(sub: "s-unverified", email: "x@example.test",
          email_verified: false, display_name: nil))
      unverified.as(Facet::IAM::OIDC::Identity::Denied).reason.should contain("not verified")

      off_domain = Facet::IAM::OIDC::Identity.resolve(db, provider,
        Facet::IAM::OIDC::Identity::Claims.new(sub: "s-off-domain", email: "x@evil.test",
          email_verified: true, display_name: nil))
      off_domain.as(Facet::IAM::OIDC::Identity::Denied).reason.should contain("not allowlisted")
    end
  end
end
