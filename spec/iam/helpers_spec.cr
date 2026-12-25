# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam/helpers"
require "../../src/doctype/seed"
require "../../src/database"
require "../support/composition_helper"

# Builds one permission line, exactly as role content stores it.
private def manifest_perm(action : String, on : String, except : Array(String)? = nil, scope : Array(String)? = nil) : JSON::Any
  raw = {
    "action" => JSON::Any.new(action),
    "on"     => JSON::Any.new(on),
  } of String => JSON::Any
  raw["except"] = JSON::Any.new(except.map { |entry| JSON::Any.new(entry) }) if except
  raw["scope"] = JSON::Any.new(scope.map { |scope_alias| JSON::Any.new(scope_alias) }) if scope
  JSON.parse(raw.to_json)
end

# Builds a role document content around the given permission lines.
private def manifest_role_content(perms : Array(JSON::Any)) : JSON::Any
  JSON.parse({permissions: perms.map(&.raw)}.to_json)
end

describe "Facet::IAM::Helpers.build_permission_manifest" do
  it "folds wildcard excepts per action under reserved *.*.except.<action> keys" do
    role = manifest_role_content([
      manifest_perm("create", "*.*", except: ["core.DocType", "core.SystemSettings"]),
      manifest_perm("read", "*.*", except: ["core.SystemSettings", "iam.OIDCProvider"]),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions["*.*"].should eq(["create", "read"])
    # Per-action fold — each action keeps its own line's carve-outs.
    permissions["*.*.except.create"].should eq(["core.DocType", "core.SystemSettings"])
    permissions["*.*.except.read"].should eq(["core.SystemSettings", "iam.OIDCProvider"])
    permissions.has_key?("*.*.except").should be_false
  end

  it "intersects the except lists of same-action wildcard lines" do
    role = manifest_role_content([
      manifest_perm("create", "*.*", except: ["core.DocType", "core.SystemSettings"]),
      manifest_perm("create", "*.*", except: ["core.SystemSettings", "iam.OIDCProvider"]),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    # A grant exists when any line matches, so a doctype is excepted only
    # when every same-action line subtracts it — the intersection.
    permissions = manifest[:permissions].not_nil!
    permissions["*.*.except.create"].should eq(["core.SystemSettings"])
  end

  it "collapses the fold when a same-action wildcard line has no except" do
    role = manifest_role_content([
      manifest_perm("create", "*.*", except: ["core.DocType"]),
      manifest_perm("create", "*.*"),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions.has_key?("*.*.except.create").should be_false
  end

  it "keeps the webhook create grant beside its $mine re-grants (B-85)" do
    role = manifest_role_content([
      manifest_perm("create", "*.*", except: ["core.DocType", "core.SystemSettings"]),
      manifest_perm("update", "*.*", except: ["core.SystemSettings", "core.Webhook"]),
      manifest_perm("read", "*.*", except: ["core.SystemSettings", "core.Webhook"]),
      manifest_perm("read", "core.Webhook", scope: ["$mine"]),
      manifest_perm("update", "core.Webhook", scope: ["$mine"]),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions["core.Webhook"].should eq(["read", "update"])
    # The create line does not subtract core.Webhook — the create fold must
    # not name it, or the frontend hides the create button the API serves.
    permissions["*.*.except.create"].should eq(["core.DocType", "core.SystemSettings"])
    permissions["*.*.except.update"].should eq(["core.SystemSettings", "core.Webhook"])
  end

  it "emits no reserved key for a wildcard line without except" do
    role = manifest_role_content([manifest_perm("read", "*.*")])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions["*.*"].should eq(["read"])
    permissions.has_key?("*.*.except.read").should be_false
  end

  it "keeps explicit doctype keys unchanged next to the reserved key" do
    role = manifest_role_content([
      manifest_perm("update", "*.*", except: ["core.Domain"]),
      manifest_perm("update", "core.Domain"),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions["core.Domain"].should eq(["update"])
    permissions["*.*"].should eq(["update"])
    permissions["*.*.except.update"].should eq(["core.Domain"])
  end

  it "normalizes a bare doctype path to the iam domain" do
    role = manifest_role_content([manifest_perm("read", "Account")])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    manifest[:permissions].not_nil!["iam.Account"].should eq(["read"])
  end

  it "emits a domain-wildcard key for a domain-wide line" do
    role = manifest_role_content([manifest_perm("read", "hr")])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions["hr.*"].should eq(["read"])
    # A domain-wide line must NOT be prefixed with `iam.` (B-121).
    permissions.has_key?("iam.hr").should be_false
  end

  it "keeps a domain-wide key beside an explicit doctype key in the same domain" do
    role = manifest_role_content([
      manifest_perm("read", "hr"),
      manifest_perm("update", "hr.Request"),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    permissions = manifest[:permissions].not_nil!
    permissions["hr.*"].should eq(["read"])
    permissions["hr.Request"].should eq(["update"])
  end

  it "carries a domain-wide line's scopes under the domain-wildcard key" do
    role = manifest_role_content([manifest_perm("create", "hr", scope: ["$mine"])])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    scopes = manifest[:scopes].not_nil!
    scopes["hr.*"].should eq({"create" => ["mine"]})
  end

  it "produces a scopes entry for wildcard lines under *.*" do
    role = manifest_role_content([manifest_perm("read", "*.*")])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    scopes = manifest[:scopes].not_nil!
    scopes["*.*"].should eq({"read" => [] of String})
  end

  it "carries the wildcard line's named scopes under scopes[*.*]" do
    role = manifest_role_content([manifest_perm("create", "*.*", scope: ["$mine"])])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    scopes = manifest[:scopes].not_nil!
    scopes["*.*"].should eq({"create" => ["mine"]})
  end

  it "merges wildcard and explicit lines per action without cross-talk" do
    role = manifest_role_content([
      manifest_perm("read", "*.*"),
      manifest_perm("read", "crm.Deal", scope: ["$mine"]),
    ])

    manifest = Facet::IAM::Helpers.build_permission_manifest(role)

    scopes = manifest[:scopes].not_nil!
    scopes["*.*"].should eq({"read" => [] of String})
    scopes["crm.Deal"].should eq({"read" => ["mine"]})
  end

  it "returns nil for both fields when the role has no permissions" do
    empty_array = manifest_role_content([] of JSON::Any)
    missing_key = JSON.parse(%({"name": "viewer"}))

    Facet::IAM::Helpers.build_permission_manifest(empty_array)[:permissions].should be_nil
    Facet::IAM::Helpers.build_permission_manifest(empty_array)[:scopes].should be_nil
    Facet::IAM::Helpers.build_permission_manifest(missing_key)[:permissions].should be_nil
    Facet::IAM::Helpers.build_permission_manifest(missing_key)[:scopes].should be_nil
  end
end

describe "Facet::IAM::Helpers.link_validity_text" do
  it "states the largest unit that divides the TTL exactly" do
    Facet::IAM::Helpers.link_validity_text(86_400).should eq("1 day")
    Facet::IAM::Helpers.link_validity_text(172_800).should eq("2 days")
    Facet::IAM::Helpers.link_validity_text(3_600).should eq("1 hour")
    Facet::IAM::Helpers.link_validity_text(7_200).should eq("2 hours")
    Facet::IAM::Helpers.link_validity_text(1_800).should eq("30 minutes")
    Facet::IAM::Helpers.link_validity_text(5_400).should eq("90 minutes")
    Facet::IAM::Helpers.link_validity_text(60).should eq("1 minute")
  end

  it "floors a non-minute multiple to whole minutes so the copy never overstates" do
    Facet::IAM::Helpers.link_validity_text(3_661).should eq("61 minutes")
  end

  it "falls back to seconds below one minute" do
    Facet::IAM::Helpers.link_validity_text(59).should eq("59 seconds")
    Facet::IAM::Helpers.link_validity_text(30).should eq("30 seconds")
    Facet::IAM::Helpers.link_validity_text(1).should eq("1 second")
  end
end

describe "Facet::IAM::Helpers account finders", tags: "db" do
  it "reads a missing account status as empty, not active" do
    with_db do |db|
      account_id = "iam_account_no_status"
      Facet::Mutation::Client.create(db, "iam", "Account",
        doc_id: account_id, content: %({"roles": []}), actioner_id: "system")

      account = Facet::IAM::Helpers.find_account_by_id(db, account_id)
      account.should_not be_nil
      account.not_nil![:status].should eq("")
    end
  end

  it "scopes both finders to iam.Account rows" do
    with_db do |db|
      contact_id = "crm_contact_not_account"
      Facet::Mutation::Client.create(db, "crm", "Contact",
        doc_id: contact_id,
        content: %({"status": "active", "roles": ["iam.Roles.admin"], "email": "contact@example.com"}),
        actioner_id: "system")

      Facet::IAM::Helpers.find_account_by_id(db, contact_id).should be_nil
      Facet::IAM::Helpers.find_account_by_email(db, "contact@example.com").should be_nil
    end
  end
end

describe "Facet::IAM::Helpers.find_role_content", tags: "db" do
  it "refuses a bare role name — only the qualified projection id resolves" do
    with_db do |db|
      ex = expect_raises(ArgumentError, /iam\.Roles\./) do
        Facet::IAM::Helpers.find_role_content(db, "admin")
      end
      (ex.message || "").should contain("admin")
    end
  end

  it "degrades to nil under APP_ENV=production — the error log replaces the raise" do
    with_db do |db|
      previous = ENV["APP_ENV"]?
      ENV["APP_ENV"] = "production"
      begin
        mark = SpecLogCapture.mark
        result = Facet::IAM::Helpers.find_role_content(db, "admin")
      ensure
        if previous
          ENV["APP_ENV"] = previous
        else
          ENV.delete("APP_ENV")
        end
      end
      result.should be_nil
      # The production path owes one error line: the method, the offending
      # value, and the expected shape.
      logged = SpecLogCapture.since(mark).join("\n")
      logged.should contain("find_role_content")
      logged.should contain("iam.Roles.")
      logged.should contain("admin")
    end
  end
end

describe "Facet::IAM::Helpers pool-safe denial audit", tags: "db" do
  after_each do
    init_suite_database_pool
  end

  it "writes the layer1 denial after a one-connection pool transaction rolls back" do
    with_db do |db|
      Facet::Doctype::Seed.ensure_doctype(db, "iam", "LoginEvent")
    end

    url = ENV.fetch("DATABASE_URL")
    Facet::Database.init(Facet::Database::ClusterConfig.new(
      databases: [
        Facet::Database::ClusterDatabase.new(
          name: "main",
          url: url,
          resources: ["*"],
          initial_pool_size: 0,
          max_pool_size: 1,
          checkout_timeout_s: 1.0,
        ),
      ],
    ))

    ctx = composition_app_ctx(
      rbac_role([rbac_perm("read", "core.DocType")], "denial_audit_role"),
      "[]",
      "alice",
    )

    result = with_db do |db|
      Facet::Database.with_transaction(db) do |txn|
        Facet::IAM::Helpers.write_layer1_denial_independent(
          txn, ctx, "update", "core", ["DocType"],
        )
        Facet::ServiceError.new(403, "Forbidden")
      end
    end
    result.should be_a(Facet::ServiceError)

    event = with_db do |db|
      db.query_one?(
        "SELECT content->>'event' FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
        "AND content->>'app' = $1",
        "app_composition", as: String)
    end
    event.should eq("layer1_denied")
  end
end
