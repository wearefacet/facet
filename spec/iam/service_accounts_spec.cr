# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/iam_helper"
require "../support/app_helper"

HTTPTest.init

# Standalone service accounts and operator-managed API keys.
#
# The operator surfaces live under `/Api/iam`:
# - POST /Api/iam/service-accounts
# - GET/POST /Api/iam/accounts/:id/keys
# - DELETE /Api/iam/accounts/:id/keys/:key_id
#
# Every route refuses machine credentials (API keys, app tokens, preview) and
# the self-service `/Api/iam/keys` routes refuse a service-account caller.

# The created operator identity and its access token.
private record SASpecActor, id : String, token : String

# Creates a human operator account and logs it in. The `roles` and
# `default_role` choose the elected active role used by every gate.
private def sa_spec_operator(
  db,
  email : String = "operator@example.com",
  password : String = "op-pass",
  roles : Array(String) = ["iam.Roles.admin"],
  default_role : String = "iam.Roles.admin",
) : SASpecActor
  id = create_test_account(db, email: email, password: password, roles: roles, default_role: default_role)
  SASpecActor.new(id, login_token(email, password))
end

private def sa_spec_headers(token : String) : HTTP::Headers
  h = bearer_headers(token)
  h["X-Requested-With"] = "XMLHttpRequest"
  h["Content-Type"] = "application/json"
  h
end

private def sa_spec_post(path : String, token : String, body : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("POST", path, headers: sa_spec_headers(token), body: body))
end

private def sa_spec_get(path : String, token : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("GET", path, headers: bearer_headers(token)))
end

private def sa_spec_delete(path : String, token : String) : HTTP::Client::Response
  call_api(HTTP::Request.new("DELETE", path, headers: sa_spec_headers(token)))
end

# Creates a service account through the operator route and returns the parsed
# 201 body.
private def sa_spec_create_account(token : String, id : String, name : String, roles : Array(String)) : JSON::Any
  resp = sa_spec_post("/Api/iam/service-accounts", token,
    {"id" => id, "name" => name, "roles" => roles}.to_json)
  assert_http_status(resp, 201)
  JSON.parse(resp.body)
end

# Counts the live service-account projections.
private def sa_spec_service_account_count(db) : Int64
  db.query_one(
    "SELECT count(*) FROM projections WHERE domain = 'iam' AND doc_type = 'Account' " \
    "AND deleted_at IS NULL AND content->>'service_account' = 'true'",
    as: Int64,
  )
end

describe "IAM service accounts and operator-managed keys", tags: ["db", "redis"] do
  around_each { |example| with_http_auth_handler(example) }

  before_each do
    with_db { |db| seed_iam_doctypes(db) }
  end

  # ── POST /Api/iam/service-accounts ──────────────────────────────────

  it "creates a standalone service account with the contract response shape and stored content" do
    with_db do |db|
      op = sa_spec_operator(db)

      resp = sa_spec_post("/Api/iam/service-accounts", op.token,
        %({"id": "ci-runner", "name": "CI Runner", "roles": ["iam.Roles.editor"]}))
      assert_http_status(resp, 201)
      body = JSON.parse(resp.body)

      id = body["id"].as_s
      id.should match(/^[0-9A-HJKMNP-TV-Z]{26}$/)
      email = body["email"].as_s
      email.should eq("ci-runner@service-acct.facet")
      email.should match(/^[a-z0-9-]+@service-acct\.facet$/)
      body["name"].as_s.should eq("CI Runner")
      body["roles"].as_a.map(&.as_s).should eq(["iam.Roles.editor"])
      body["default_role"].as_s.should eq("iam.Roles.editor")
      body["organizational_unit"].as_s.should eq("/")

      content = db.query_one("SELECT content FROM projections WHERE id = $1", id, as: JSON::Any).as_h
      content["service_account"].as_bool.should be_true
      content["status"].as_s.should eq("active")
      content["email"].as_s.should eq(email)
      content["name"].as_s.should eq("CI Runner")
      content["roles"].as_a.map(&.as_s).should eq(["iam.Roles.editor"])
      content["default_role"].as_s.should eq("iam.Roles.editor")
      content["organizational_unit"].as_s.should eq("/")

      # The mutation attributes the create to the operator, not to `system`.
      actioner = db.query_one(
        "SELECT actioner_id FROM mutations WHERE domain = 'iam' AND doc_type = 'Account' " \
        "AND doc_id = $1 AND action = 'create' ORDER BY idx DESC LIMIT 1",
        id, as: String)
      actioner.should eq(op.id)
    end
  end

  it "refuses a duplicate id with 422 and creates nothing extra" do
    with_db do |db|
      op = sa_spec_operator(db)

      first = sa_spec_create_account(op.token, "ci-runner", "CI Runner", ["iam.Roles.editor"])
      first["email"].as_s.should eq("ci-runner@service-acct.facet")

      resp = sa_spec_post("/Api/iam/service-accounts", op.token,
        {"id" => "ci-runner", "name" => "Other Name", "roles" => ["iam.Roles.editor"]}.to_json)
      assert_http_status(resp, 422)
      JSON.parse(resp.body)["error"].as_s.should contain("already used by another account")
      sa_spec_service_account_count(db).should eq(1)
    end
  end

  it "accepts an optional organizational_unit and normalizes its boundaries" do
    with_db do |db|
      op = sa_spec_operator(db)

      resp = sa_spec_post("/Api/iam/service-accounts", op.token,
        %q({"id": "ou-runner", "name": "OU Runner", "roles": ["iam.Roles.editor"], "organizational_unit": "engineering/team"}))
      assert_http_status(resp, 201)
      body = JSON.parse(resp.body)
      body["organizational_unit"].as_s.should eq("/engineering/team/")

      content = db.query_one("SELECT content FROM projections WHERE id = $1", body["id"].as_s, as: JSON::Any)
      content["organizational_unit"].as_s.should eq("/engineering/team/")

      blank = sa_spec_post("/Api/iam/service-accounts", op.token,
        %q({"id": "ou-root", "name": "OU Root", "roles": ["iam.Roles.editor"], "organizational_unit": "   "}))
      assert_http_status(blank, 201)
      JSON.parse(blank.body)["organizational_unit"].as_s.should eq("/")

      null_ou = sa_spec_post("/Api/iam/service-accounts", op.token,
        %q({"id": "ou-null", "name": "OU Null", "roles": ["iam.Roles.editor"], "organizational_unit": null}))
      assert_http_status(null_ou, 201)
      JSON.parse(null_ou.body)["organizational_unit"].as_s.should eq("/")
    end
  end

  it "uses the pinned iam.service_accounts.email_domain setting" do
    with_db do |db|
      ensure_settings_doc(db)
      pin_settings(db, %({"iam": {"service_accounts": {"email_domain": "custom.test"}}}))
      op = sa_spec_operator(db)

      sa = sa_spec_create_account(op.token, "test-service", "Custom Domain", ["iam.Roles.editor"])
      sa["email"].as_s.should eq("test-service@custom.test")
    end
  end

  it "validates the create body and the role references with 422" do
    with_db do |db|
      op = sa_spec_operator(db)

      scenarios = [
        { %q({"name": "No Id", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "   ", "name": "Blank Id", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "Upper", "name": "Upper Id", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "has space", "name": "Space Id", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "has@at", "name": "At Id", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "-leading", "name": "Leading Hyphen", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "trailing-", "name": "Trailing Hyphen", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "under_score", "name": "Underscore", "roles": ["iam.Roles.editor"]}), "id" },
        { %q({"id": "app-reserved", "name": "Reserved", "roles": ["iam.Roles.editor"]}), "reserved" },
        { %q({"id": "no-name", "roles": ["iam.Roles.editor"]}), "name" },
        { %q({"id": "blank-name", "name": "   ", "roles": ["iam.Roles.editor"]}), "name" },
        { %q({"id": "no-roles", "name": "No Roles"}), "roles" },
        { %q({"id": "empty-roles", "name": "Empty Roles", "roles": []}), "roles" },
        { %q({"id": "not-strings", "name": "Not Strings", "roles": [123]}), "roles" },
        { %q({"id": "dupes", "name": "Dupes", "roles": ["iam.Roles.editor", "iam.Roles.editor"]}), "duplicate" },
        { %q({"id": "unknown", "name": "Unknown", "roles": ["iam.Roles.nope"]}), "does not exist" },
        { %q({"id": "malformed", "name": "Malformed", "roles": ["editor"]}), "fully-qualified role reference" },
        { %q({"id": "bad-ou", "name": "Bad OU", "roles": ["iam.Roles.editor"], "organizational_unit": 42}), "'organizational_unit' must be a string" },
        { %q({"id": "bad-json", "name": "Bad JSON", "roles": }), "Invalid JSON" },
      ]
      scenarios.each do |body, needle|
        resp = sa_spec_post("/Api/iam/service-accounts", op.token, body)
        assert_http_status(resp, 422)
        JSON.parse(resp.body)["error"].as_s.should contain(needle)
      end

      sa_spec_service_account_count(db).should eq(0)
    end
  end

  it "refuses a role above the caller level with 403 and creates nothing" do
    with_db do |db|
      editor = sa_spec_operator(db, email: "editor-op@example.com",
        roles: ["iam.Roles.editor"], default_role: "iam.Roles.editor")

      resp = sa_spec_post("/Api/iam/service-accounts", editor.token,
        %({"id": "overreaching", "name": "Overreaching", "roles": ["iam.Roles.admin"]}))
      assert_http_status(resp, 403)

      sa_spec_service_account_count(db).should eq(0)
    end
  end

  it "refuses a caller without create authority on iam.Account (403)" do
    with_db do |db|
      viewer = sa_spec_operator(db, email: "viewer-op@example.com",
        roles: ["iam.Roles.viewer"], default_role: "iam.Roles.viewer")

      resp = sa_spec_post("/Api/iam/service-accounts", viewer.token,
        %({"id": "viewer-made", "name": "Viewer Made", "roles": ["iam.Roles.viewer"]}))
      assert_http_status(resp, 403)

      sa_spec_service_account_count(db).should eq(0)
    end
  end

  it "refuses an API-key caller and an app-scoped token (403)" do
    with_db do |db|
      op = sa_spec_operator(db)
      key = Facet::IAM::ApiKey.generate(db, op.id, "iam.Roles.admin", "operator-key")

      key_resp = sa_spec_post("/Api/iam/service-accounts", key.key,
        %({"id": "key-caller", "name": "Key Caller", "roles": ["iam.Roles.editor"]}))
      assert_http_status(key_resp, 403)

      seed_app_doctypes(db)
      app_id, _client_id = create_test_app(db, "sa-app-token-#{unique_suffix}",
        grants: [oauth_grant("crm.Contact", [oauth_action("read", required: true)])])
      role_id = create_test_role(db, "sa_reader_#{unique_suffix}", [oauth_perm("read", "crm.Contact")])
      app_account = create_test_account(db, email: "app-token-op@example.com",
        roles: [role_id], default_role: role_id)
      app_token = sign_app_token(app_account, role_id, app_id)

      app_resp = sa_spec_post("/Api/iam/service-accounts", app_token,
        %({"id": "app-made", "name": "App Made", "roles": ["iam.Roles.editor"]}))
      assert_http_status(app_resp, 403)

      sa_spec_service_account_count(db).should eq(0)
    end
  end

  it "refuses a cookie session without the CSRF header (403)" do
    with_db do |db|
      op = sa_spec_operator(db)

      headers = HTTP::Headers{
        "Cookie"       => "auth_token=#{op.token}",
        "Content-Type" => "application/json",
      }
      resp = call_api_raw(HTTP::Request.new("POST", "/Api/iam/service-accounts",
        headers: headers, body: %({"id": "csrf-made", "name": "Csrf Made", "roles": ["iam.Roles.editor"]})))
      assert_http_status(resp, 403)
      JSON.parse(resp.body)["error"].as_s.should contain("CSRF")

      sa_spec_service_account_count(db).should eq(0)
    end
  end

  # ── POST /Api/iam/accounts/:id/keys ─────────────────────────────────

  it "issues a key, verifies it, allows several active keys, and records By= on the audit event" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "deploy-bot", "Deploy Bot", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s

      first = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "ci"}))
      assert_http_status(first, 201)
      body = JSON.parse(first.body)

      raw_key = body["key"].as_s
      raw_key.starts_with?(Facet::IAM::ApiKey::PREFIX).should be_true
      raw_key.size.should eq(30)
      body["id"].as_s.should_not be_empty
      body["display_prefix"].as_s.should eq(raw_key[0, 10])
      body["expires_at"].raw.should be_nil
      body["role_id"].as_s.should eq("iam.Roles.editor")

      verified = Facet::IAM::ApiKey.verify(db, raw_key)
      verified.should_not be_nil
      v = verified.as(Facet::IAM::ApiKey::Verified)
      v.account_id.should eq(sa_id)
      v.role_id.should eq("iam.Roles.editor")

      detail = db.query_one(
        "SELECT content->>'details' FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
        "AND content->>'event' = 'api_key_created' AND deleted_at IS NULL ORDER BY id DESC LIMIT 1",
        as: String?,
      )
      detail.to_s.should contain("By=#{op.id}")

      # No auto-revoke: a second key coexists with the first.
      second = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "ci-2"}))
      assert_http_status(second, 201)
      Facet::IAM::ApiKey.list(db, sa_id).size.should eq(2)
      Facet::IAM::ApiKey.verify(db, raw_key).should_not be_nil
      Facet::IAM::ApiKey.verify(db, JSON.parse(second.body)["key"].as_s).should_not be_nil
    end
  end

  it "defaults the role to default_role, then the only role, and accepts an explicit role" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "two-roles", "Two Roles", ["iam.Roles.viewer", "iam.Roles.editor"])
      sa_id = sa["id"].as_s

      default_resp = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "default"}))
      assert_http_status(default_resp, 201)
      JSON.parse(default_resp.body)["role_id"].as_s.should eq("iam.Roles.viewer")

      explicit = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token,
        %({"name": "explicit", "role": "iam.Roles.editor"}))
      assert_http_status(explicit, 201)
      JSON.parse(explicit.body)["role_id"].as_s.should eq("iam.Roles.editor")

      # Several roles with no default role: the request must name one.
      db.exec("UPDATE projections SET content = content - 'default_role' WHERE id = $1", sa_id)
      missing = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "no-role"}))
      assert_http_status(missing, 422)
      JSON.parse(missing.body)["error"].as_s.should contain("'role' is required")

      # One role with no default role: that only role is used.
      db.exec("UPDATE projections SET content = jsonb_set(content, '{roles}', '[\"iam.Roles.editor\"]'::jsonb) WHERE id = $1", sa_id)
      single = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "single"}))
      assert_http_status(single, 201)
      JSON.parse(single.body)["role_id"].as_s.should eq("iam.Roles.editor")
    end
  end

  it "refuses a malformed role, an unassigned role, and a role without api connectivity (422)" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "role-checks", "Role Checks", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s

      malformed = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token,
        %({"name": "bad-shape", "role": "editor"}))
      assert_http_status(malformed, 422)
      JSON.parse(malformed.body)["error"].as_s.should eq(
        "role must be a fully-qualified role reference (iam.Roles.{name})")

      unassigned = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token,
        %({"name": "unassigned", "role": "iam.Roles.viewer"}))
      assert_http_status(unassigned, 422)
      JSON.parse(unassigned.body)["error"].as_s.should contain("is not assigned to this account")

      no_api_role = create_test_role(db, "sa_no_api", [oauth_perm("read", "*.*")], 20, connectivity: ["webhook"])
      db.exec(
        "UPDATE projections SET content = jsonb_set(content, '{roles}', $2::jsonb) WHERE id = $1",
        sa_id, ["iam.Roles.editor", no_api_role].to_json,
      )
      no_api = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token,
        %({"name": "no-api", "role": "#{no_api_role}"}))
      assert_http_status(no_api, 422)
      JSON.parse(no_api.body)["error"].as_s.should contain("excludes the 'api' channel")
    end
  end

  it "refuses a non-active service account (422)" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "paused-bot", "Paused Bot", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s
      db.exec("UPDATE projections SET content = jsonb_set(content, '{status}', '\"suspended\"'::jsonb) WHERE id = $1", sa_id)

      resp = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "paused"}))
      assert_http_status(resp, 422)
      JSON.parse(resp.body)["error"].as_s.should eq("Account is suspended")
    end
  end

  it "refuses an app-linked service account (422) for both reference shapes" do
    with_db do |db|
      seed_app_doctypes(db)
      op = sa_spec_operator(db)

      qualified_sa = sa_spec_create_account(op.token, "bot-one", "App Bot One", ["iam.Roles.editor"])
      bare_sa = sa_spec_create_account(op.token, "bot-two", "App Bot Two", ["iam.Roles.editor"])

      Facet::Mutation::Client.create(db, "app", "App",
        doc_id: "app-linked-1",
        content: {
          "slug"               => "app-linked-1",
          "name"               => "Linked One",
          "status"             => "active",
          "service_account_id" => "iam.Account.#{qualified_sa["id"].as_s}",
        }.to_json,
        actioner_id: "system")
      Facet::Mutation::Client.create(db, "app", "App",
        doc_id: "app-linked-2",
        content: {
          "slug"               => "app-linked-2",
          "name"               => "Linked Two",
          "status"             => "active",
          "service_account_id" => bare_sa["id"].as_s,
        }.to_json,
        actioner_id: "system")

      [qualified_sa, bare_sa].each do |sa|
        resp = sa_spec_post("/Api/iam/accounts/#{sa["id"].as_s}/keys", op.token, %({"name": "app-key"}))
        assert_http_status(resp, 422)
        JSON.parse(resp.body)["error"].as_s.should contain("POST /Api/app/:id/api-key")
      end
    end
  end

  it "enforces the pinned-role authority gate (403)" do
    with_db do |db|
      admin = sa_spec_operator(db)
      sa = sa_spec_create_account(admin.token, "authority-bot", "Authority Bot",
        ["iam.Roles.viewer", "iam.Roles.editor"])
      sa_id = sa["id"].as_s

      op_role = create_test_role(db, "sa_provisioner", [
        oauth_perm("provision_credentials", "iam.Account"),
        oauth_perm("read", "iam.Account"),
        oauth_perm("read", "*.*"),
      ], 50)
      create_test_account(db, email: "provisioner@example.com", password: "pw-pw-pw",
        roles: [op_role], default_role: op_role)
      op_token = login_token("provisioner@example.com", "pw-pw-pw")

      # viewer (level 20, read *.*) is within the caller's authority.
      allowed = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op_token,
        %({"name": "ok", "role": "iam.Roles.viewer"}))
      assert_http_status(allowed, 201)

      # editor demands create/update/delete the caller does not hold.
      denied = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op_token,
        %({"name": "denied", "role": "iam.Roles.editor"}))
      assert_http_status(denied, 403)
    end
  end

  it "refuses a target account above the caller ceiling on list, issue, and revoke (403)" do
    with_db do |db|
      admin = sa_spec_operator(db)
      sa = sa_spec_create_account(admin.token, "high-bot", "High Bot", ["iam.Roles.admin"])
      sa_id = sa["id"].as_s

      op_role = create_test_role(db, "sa_low_operator", [
        oauth_perm("provision_credentials", "iam.Account"),
        oauth_perm("read", "iam.Account"),
      ], 50)
      create_test_account(db, email: "low-op@example.com", password: "pw-pw-pw",
        roles: [op_role], default_role: op_role)
      low_token = login_token("low-op@example.com", "pw-pw-pw")

      assert_http_status(sa_spec_get("/Api/iam/accounts/#{sa_id}/keys", low_token), 403)
      assert_http_status(
        sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", low_token, %({"name": "nope"})), 403)
      assert_http_status(
        sa_spec_delete("/Api/iam/accounts/#{sa_id}/keys/does-not-matter", low_token), 403)
    end
  end

  it "refuses API-key callers on the operator key routes (403)" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "no-key-caller", "No Key Caller", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s
      key = Facet::IAM::ApiKey.generate(db, op.id, "iam.Roles.admin", "human-op-key")

      assert_http_status(sa_spec_get("/Api/iam/accounts/#{sa_id}/keys", key.key), 403)
      assert_http_status(
        sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", key.key, %({"name": "x"})), 403)
      assert_http_status(
        sa_spec_delete("/Api/iam/accounts/#{sa_id}/keys/whatever", key.key), 403)
    end
  end

  # ── GET /Api/iam/accounts/:id/keys ──────────────────────────────────

  it "lists key metadata without secrets" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "lister", "Lister", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s

      issued = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "deploy"}))
      assert_http_status(issued, 201)
      issued_body = JSON.parse(issued.body)

      listed = sa_spec_get("/Api/iam/accounts/#{sa_id}/keys", op.token)
      assert_http_status(listed, 200)
      rows = JSON.parse(listed.body).as_a
      rows.size.should eq(1)
      row = rows.first.as_h

      row["id"].as_s.should eq(issued_body["id"].as_s)
      row["name"].as_s.should eq("deploy")
      row["display_prefix"].as_s.should eq(issued_body["display_prefix"].as_s)
      row["role_id"].as_s.should eq("iam.Roles.editor")
      row["created_at"].as_s.should_not be_empty
      row["expires_at"].raw.should be_nil
      row["last_used_at"].raw.should be_nil
      row["revoked_at"].raw.should be_nil
      row.has_key?("key").should be_false
      row.has_key?("secret_hash").should be_false
    end
  end

  it "answers 404 for an unknown account on the list route" do
    with_db do |db|
      op = sa_spec_operator(db)

      resp = sa_spec_get("/Api/iam/accounts/missing-account/keys", op.token)
      assert_http_status(resp, 404)
      JSON.parse(resp.body)["error"].as_s.should eq("Account not found")
    end
  end

  it "refuses a human account target on list, issue, and revoke (422)" do
    with_db do |db|
      op = sa_spec_operator(db)
      human_id = create_test_account(db, email: "human-target@example.com")

      list = sa_spec_get("/Api/iam/accounts/#{human_id}/keys", op.token)
      assert_http_status(list, 422)
      JSON.parse(list.body)["error"].as_s.should eq(Facet::IAM::ServiceAccounts::HUMAN_ACCOUNT_MESSAGE)

      issue = sa_spec_post("/Api/iam/accounts/#{human_id}/keys", op.token, %({"name": "no"}))
      assert_http_status(issue, 422)
      JSON.parse(issue.body)["error"].as_s.should eq(Facet::IAM::ServiceAccounts::HUMAN_ACCOUNT_MESSAGE)

      revoke = sa_spec_delete("/Api/iam/accounts/#{human_id}/keys/whatever", op.token)
      assert_http_status(revoke, 422)
      JSON.parse(revoke.body)["error"].as_s.should eq(Facet::IAM::ServiceAccounts::HUMAN_ACCOUNT_MESSAGE)
    end
  end

  # ── DELETE /Api/iam/accounts/:id/keys/:key_id ───────────────────────

  it "revokes a key idempotently, is ownership-gated, and records By= on the audit event" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "revoke-bot", "Revoke Bot", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s
      other = sa_spec_create_account(op.token, "other-bot", "Other Bot", ["iam.Roles.editor"])
      other_id = other["id"].as_s

      issued = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "deploy"}))
      assert_http_status(issued, 201)
      issued_body = JSON.parse(issued.body)
      key_id = issued_body["id"].as_s
      raw_key = issued_body["key"].as_s

      # Another service account cannot address this key.
      foreign = sa_spec_delete("/Api/iam/accounts/#{other_id}/keys/#{key_id}", op.token)
      assert_http_status(foreign, 404)
      JSON.parse(foreign.body)["error"].as_s.should eq("Not found")

      unknown = sa_spec_delete("/Api/iam/accounts/#{sa_id}/keys/no-such-key", op.token)
      assert_http_status(unknown, 404)

      first = sa_spec_delete("/Api/iam/accounts/#{sa_id}/keys/#{key_id}", op.token)
      assert_http_status(first, 200)
      JSON.parse(first.body)["revoked"].as_bool.should be_true
      Facet::IAM::ApiKey.verify(db, raw_key).should be_nil

      second = sa_spec_delete("/Api/iam/accounts/#{sa_id}/keys/#{key_id}", op.token)
      assert_http_status(second, 200)
      JSON.parse(second.body)["revoked"].as_bool.should be_false

      events = db.query_all(
        "SELECT content->>'details' FROM projections WHERE domain = 'iam' AND doc_type = 'LoginEvent' " \
        "AND content->>'event' = 'api_key_revoked' AND deleted_at IS NULL",
        as: String?,
      )
      events.size.should eq(1)
      events.first.to_s.should contain("By=#{op.id}")
    end
  end

  # ── Self-service refusal for service accounts ───────────────────────

  it "refuses service-account callers on the self-service /Api/iam/keys routes (403)" do
    with_db do |db|
      op = sa_spec_operator(db)
      sa = sa_spec_create_account(op.token, "self-service-bot", "Self Service Bot", ["iam.Roles.editor"])
      sa_id = sa["id"].as_s

      issued = sa_spec_post("/Api/iam/accounts/#{sa_id}/keys", op.token, %({"name": "bot"}))
      assert_http_status(issued, 201)
      issued_body = JSON.parse(issued.body)
      raw_key = issued_body["key"].as_s
      key_id = issued_body["id"].as_s
      refusal = Facet::IAM::Routes::SERVICE_ACCOUNT_SELF_SERVICE_REFUSAL

      listed = sa_spec_get("/Api/iam/keys", raw_key)
      assert_http_status(listed, 403)
      JSON.parse(listed.body)["error"].as_s.should eq(refusal)

      created = sa_spec_post("/Api/iam/keys", raw_key,
        %({"name": "escape", "role": "iam.Roles.editor"}))
      assert_http_status(created, 403)
      JSON.parse(created.body)["error"].as_s.should eq(refusal)

      deleted = sa_spec_delete("/Api/iam/keys/#{key_id}", raw_key)
      assert_http_status(deleted, 403)
      JSON.parse(deleted.body)["error"].as_s.should eq(refusal)

      # No new key was minted and the original key is still alive.
      Facet::IAM::ApiKey.list(db, sa_id).size.should eq(1)
      Facet::IAM::ApiKey.verify(db, raw_key).should_not be_nil
    end
  end

  it "keeps self-service /Api/iam/keys working for a human account" do
    with_db do |db|
      create_test_account(db, email: "plain-human@example.com", password: "pw-pw-pw")
      token = login_token("plain-human@example.com", "pw-pw-pw")

      created = sa_spec_post("/Api/iam/keys", token,
        %({"name": "mine", "role": "iam.Roles.admin"}))
      assert_http_status(created, 201)
      raw_key = JSON.parse(created.body)["key"].as_s

      listed = sa_spec_get("/Api/iam/keys", raw_key)
      assert_http_status(listed, 200)
      rows = JSON.parse(listed.body).as_a
      rows.size.should eq(1)
      rows.first["name"].as_s.should eq("mine")
    end
  end
end
