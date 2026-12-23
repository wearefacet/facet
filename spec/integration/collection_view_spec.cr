# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "json"

# Initialize the HTTP handler chain once (idempotent across spec files)
HTTPTest.init

# ─────────────────────────────────────────────────────────────────────────────────
# CollectionView integration — schema, document validation, child CRUD,
# RBAC scope enforcement (general vs personal), and Lua ownership rules.
#
# These tests exercise the full lifecycle of core.CollectionView, a child
# doctype of core.DocType. They cover:
#   - Schema parsing and field validation
#   - Document-level validation
#   - Child CRUD via HTTP routes (`/Api/core/DocType/:id/collection_view`)
#   - RBAC scope enforcement: general (owner_id is null) vs personal
#     (owner_id = creator) via the `mine` and `general` named scopes
#   - Lua create-hook owner_id forcing based on the create permission's
#     scope alias, and owner_id immutability on update
# ─────────────────────────────────────────────────────────────────────────────────

# Load the seeded core.CollectionView definition from the seed directory
def cv_defn
  Facet::Doctype::DoctypeDefinition.from_yaml(File.read("data/seeds/core.CollectionView/definition.yml"))
end

# Helper: create a minimal core.DocType document and return its ID
def cv_create_test_doctype_id : String
  with_db do |db|
    # Re-ensure the core doctypes (truncated by before_each) so that the
    # core.CollectionView definition and the core.DocType definition (with
    # children.collection_view) exist. Idempotent within a single test.
    %w[core.DocType core.Domain core.CollectionView].each do |dir|
      domain, doctype = dir.split(".", 2)
      Facet::Doctype::Seed.ensure_doctype(db, domain, doctype)
    end
    Facet::Doctype::DefinitionStore.cache.clear
    doctype_name = "TCView#{unique_suffix(8)}"
    defn = Facet::Doctype::DoctypeDefinition.from_json(JSON::Any.new({
      "doctype"        => JSON::Any.new(doctype_name),
      "domain"         => JSON::Any.new("core"),
      "schema_version" => JSON::Any.new(1_i64),
      "aggregate_root" => JSON::Any.new(true),
      "search"         => JSON::Any.new("{{ display_name }}"),
      "fields"         => JSON::Any.new({
        "name"   => JSON::Any.new({"type" => JSON::Any.new("string")}),
        "status" => JSON::Any.new({
          "type"    => JSON::Any.new("enum"),
          "values"  => JSON::Any.new([JSON::Any.new({"key" => JSON::Any.new("open"), "label" => JSON::Any.new("Open")})]),
          "filters" => JSON::Any.new([JSON::Any.new("equality")]),
        }),
      }),
    }.transform_values &.as(JSON::Any)).to_json)
    result = Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
    expect_create_success(result).projection.id
  end
end

# Creates a CollectionView on the given doctype via HTTP and returns the parsed response data
def create_collection_view_via_http(doctype_id : String, name : String, surface : String = "table", config : String? = nil)
  body_parts = [] of String
  body_parts << "\"name\": \"#{name}\""
  body_parts << "\"surface\": \"#{surface}\""
  if c = config
    body_parts << "\"config\": #{c}"
  end
  body = "{#{body_parts.join(",")}}"

  resp = call_api(HTTP::Request.new("POST", "/Api/core/DocType/#{doctype_id}/collection_view", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: body))
  {resp: resp, data: JSON.parse(resp.body)}
end

# ── RBAC helper constructors for the CollectionView specs ───────────────

# Ensures the account row exists — the owner_id reference values used in
# the immutability tests must pass the authoring-time existence check
# before the CollectionView Lua hook runs.
def cv_ensure_account(account_id : String) : Nil
  with_db do |db|
    ensure_iam_account(db, account_id)
  end
end

def cv_auth_with(perms : Array(Facet::RBAC::Permission), account_id : String) : Facet::RBAC::AuthContext
  role = Facet::RBAC::ActiveRole.new(
    role_id: "test_collection_view_role",
    visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
    permissions: perms,
  )
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

# ── RBAC helper constructors for the CollectionView specs ──────────────
#
# CollectionView is a `member_of` child of core.DocType: every route that
# touches it is a nested child route, and nested routes authorize on the
# COMPOSITION path (`["DocType", "CollectionView"]`). The definition-plane
# carve-out also accepts the bare child path (`["CollectionView"]`) — the line
# a role author writes and the frontend checks — so both shapes are exercised
# below. The flat child route itself is refused for `member_of` doctypes.

PATH = ["DocType", "CollectionView"]

# The bare child path a role author naturally writes (`create core.CollectionView`).
# The definition-plane carve-out accepts it alongside the composition path, so a
# role scoped to the child doctype works on the nested route.
BARE_PATH = ["CollectionView"]

def cv_create_perm_bare(scope : String | Array(String)? = nil) : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(
    action: "create", domain: "core", path: BARE_PATH, scope: scope
  )
end

def cv_create_perm(scope : String | Array(String)? = nil) : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(
    action: "create", domain: "core", path: PATH, scope: scope
  )
end

def cv_read_perm(scope : String | Array(String)? = nil) : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(
    action: "read", domain: "core", path: PATH, scope: scope
  )
end

def cv_update_perm(scope : String | Array(String)? = nil) : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(
    action: "update", domain: "core", path: PATH, scope: scope
  )
end

def cv_delete_perm(scope : String | Array(String)? = nil) : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(
    action: "delete", domain: "core", path: PATH, scope: scope
  )
end

# Read permission on the parent DocType so the parent gate in nested
# routing (ReadEnforcer.parent_authorized?) passes. The nested CollectionView
# path is subtracted via `except` — the documented "blanket line steps aside
# for a scoped re-grant" shape — so an unrestricted parent read cannot swallow
# a scoped nested read through the intra-role OR union.
def cv_doctype_read_perm : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(
    action: "read", domain: "core", path: ["DocType"],
    except: ["core.DocType.CollectionView"],
  )
end

# Read permission on `iam.Account`: `owner_id` is a reference field, so the
# B-356 reference check resolves the owner row under the caller's read
# scope. Specs that exercise the CollectionView owner rules therefore need
# this grant — without it the owner value is refused as unreadable before
# the Lua hook ever runs.
def cv_account_read_perm : Facet::RBAC::Permission
  Facet::RBAC::Permission.new(action: "read", domain: "iam", path: ["Account"])
end

describe "core.CollectionView" do
  # ──────────────────────────────────────────────────────────────────────────
  # 1. Schema parsing and validation
  # ──────────────────────────────────────────────────────────────────────────
  describe "schema" do
    it "parses the definition, fields, scopes and parent child link" do
      # parses core.CollectionView
      defn = cv_defn
      defn.doctype.should eq("CollectionView")
      defn.domain.should eq("core")
      defn.schema_version.should eq(1)
      defn.aggregate_root.should be_false
      defn.member_of.should eq("DocType")
      Facet::Doctype::Validation.validate(defn).should be_empty

      # has expected fields: name, surface, config, owner_id
      fields = cv_defn.fields
      fields.has_key?("name").should be_true
      fields.has_key?("surface").should be_true
      fields.has_key?("config").should be_true
      fields.has_key?("owner_id").should be_true

      # surface is an enum with table, calendar, kanban, and grid
      field = cv_defn.fields["surface"]
      field.type.not_nil!.type_name.should eq("enum")
      field.values.not_nil!.map(&.key).should contain("table")
      field.values.not_nil!.map(&.key).should contain("calendar")
      field.values.not_nil!.map(&.key).should contain("kanban")
      field.values.not_nil!.map(&.key).should contain("grid")
      field.values.not_nil!.size.should eq(4)

      # name is a required string
      field = cv_defn.fields["name"]
      field.type.not_nil!.type_name.should eq("string")
      field.required.should be_true

      # owner_id is a reference to iam.Account
      field = cv_defn.fields["owner_id"]
      field.type.not_nil!.type_name.should eq("reference")
      field.doctype.should eq("iam.Account")

      # declares the mine and general named scopes
      scopes = cv_defn.scopes
      scopes.has_key?("mine").should be_true
      scopes["mine"].where["owner_id"].should eq("$self")
      scopes.has_key?("general").should be_true
      scopes["general"].where["owner_id"].should eq("$null")

      # core.DocType seed includes children.collection_view → CollectionView
      core_dt_defn = Facet::Doctype::DoctypeDefinition.from_yaml(File.read("data/seeds/core.DocType/definition.yml"))
      core_dt_defn.children.has_key?("collection_view").should be_true
      core_dt_defn.children["collection_view"].doctype.should eq("CollectionView")
      core_dt_defn.children["collection_view"].collection?.should be_true
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # 2. Document-level validation
  # ──────────────────────────────────────────────────────────────────────────
  describe "document validation" do
    it "accepts valid documents and rejects invalid required and surface values" do
      # accepts a minimal personal CollectionView
      doc = JSON.parse(%({
        "name": "My Pipeline",
        "surface": "table"
      }))
      Facet::Document::Validation.validate(doc, cv_defn).should be_empty

      # accepts a general CollectionView with table config
      doc = JSON.parse(%({
        "name": "All",
        "surface": "table",
        "config": { "columns": [{ "key": "name" }, { "key": "status" }] }
      }))
      Facet::Document::Validation.validate(doc, cv_defn).should be_empty

      # accepts a calendar CollectionView with calendar config
      doc = JSON.parse(%({
        "name": "Timeline",
        "surface": "calendar",
        "config": { "calendar": { "discriminator": "expected_close_date", "week_start": "monday" } }
      }))
      Facet::Document::Validation.validate(doc, cv_defn).should be_empty

      # accepts a kanban CollectionView with kanban config
      doc = JSON.parse(%({
        "name": "Pipeline",
        "surface": "kanban",
        "config": { "kanban": { "mode": "values", "group_by": "status", "page_size": 25 } }
      }))
      Facet::Document::Validation.validate(doc, cv_defn).should be_empty

      # accepts a grid CollectionView with columns and grid settings
      doc = JSON.parse(%({
        "name": "Sheet",
        "surface": "grid",
        "config": { "columns": [{ "key": "name" }], "grid": { "frozen": 1 } }
      }))
      Facet::Document::Validation.validate(doc, cv_defn).should be_empty

      # rejects missing name
      doc = JSON.parse(%({"surface": "table"}))
      errs = Facet::Document::Validation.validate(doc, cv_defn)
      errs.any? { |e| e.field == "name" && e.code == "required" }.should be_true

      # rejects missing surface
      doc = JSON.parse(%({"name": "All"}))
      errs = Facet::Document::Validation.validate(doc, cv_defn)
      errs.any? { |e| e.field == "surface" && e.code == "required" }.should be_true

      # rejects an unknown surface
      doc = JSON.parse(%({"name": "All", "surface": "matrix"}))
      errs = Facet::Document::Validation.validate(doc, cv_defn)
      errs.any? { |e| e.field == "surface" && e.message.includes?("matrix") }.should be_true
    end
  end

  # ─────────────────────────────────────────────────────────────────────────────────
  # 3. HTTP integration — CollectionView as child of core.DocType
  #
  # The seeded core.DocType definition includes children.collection_view → CollectionView,
  # so the child routing automatically resolves POST/GET/PATCH/DELETE
  # on /Api/core/DocType/:id/collection_view.
  # ─────────────────────────────────────────────────────────────────────────────────
  describe "HTTP child CRUD", tags: "db" do
    before_each do
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    end

    it "creates, lists, reads, updates and deletes child views" do
      # creates a view via child route (system bypass → general view)
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      result = create_collection_view_via_http(doctype_id, "All", "table", %({"columns": [{"key": "name"}]}))
      assert_http_status(result[:resp], 201)

      data = result[:data]["data"]
      data["name"].as_s.should eq("All")
      data["surface"].as_s.should eq("table")
      data["config"]["columns"].as_a.size.should eq(1)

      # lists views for a doctype
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id

      # `cv_create_test_doctype_id` now seeds one general "All Records"
      # view automatically (see `Doctype::Create.seed_default_collection_view`).
      # Tests in this block create additional views on top — assertions
      # filter out the seeded view by name so they stay focused on the HTTP
      # behaviour they exercise.
      create_collection_view_via_http(doctype_id, "All")
      create_collection_view_via_http(doctype_id, "Personal")

      response = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view"))
      assert_http_status(response, 200)
      body = JSON.parse(response.body)
      created = body["data"].as_a.reject { |v| v["data"]["name"].as_s == "All Records" }
      created.size.should eq(2)

      # reads a specific view
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      result = create_collection_view_via_http(doctype_id, "All", "table", %({"columns": [{"key": "name"}]}))
      view_id = result[:data]["meta"]["id"].as_s

      response = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}"))
      assert_http_status(response, 200)
      body = JSON.parse(response.body)
      body["data"]["name"].as_s.should eq("All")

      # creates and reads back a kanban view
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      result = create_collection_view_via_http(doctype_id, "Pipeline", "kanban", %({"kanban": {"mode": "values", "group_by": "status", "page_size": 25, "filters": {}, "sort": ["-updated_at"]}}))
      assert_http_status(result[:resp], 201)

      data = result[:data]["data"]
      data["surface"].as_s.should eq("kanban")
      data["config"]["kanban"]["mode"].as_s.should eq("values")
      data["config"]["kanban"]["group_by"].as_s.should eq("status")

      view_id = result[:data]["meta"]["id"].as_s
      response = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}"))
      assert_http_status(response, 200)
      body = JSON.parse(response.body)
      body["data"]["surface"].as_s.should eq("kanban")
      body["data"]["config"]["kanban"]["mode"].as_s.should eq("values")
      body["data"]["config"]["kanban"]["group_by"].as_s.should eq("status")

      # updates a view's config
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      result = create_collection_view_via_http(doctype_id, "All")
      view_id = result[:data]["meta"]["id"].as_s

      patch_body = %({"config": {"columns": [{"key": "name"}, {"key": "status"}]}})
      response = call_api(HTTP::Request.new("PATCH", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: patch_body))
      assert_http_status(response, 200)

      # rejects updating owner_id (immutable general vs personal)
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      cv_ensure_account("account_a")
      # Create the view as an unrestricted-permission caller (general view, owner_id nil).
      Fiber.current.auth_context = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm(nil), cv_read_perm, cv_update_perm(nil), cv_account_read_perm],
        "account_admin",
      )
      result = create_collection_view_via_http(doctype_id, "All")
      view_id = result[:data]["meta"]["id"].as_s

      # Try to change owner_id to a different account — must be rejected.
      patch_body = %({"owner_id": "account_a"})
      response = call_api(HTTP::Request.new("PATCH", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: patch_body))
      assert_http_status(response, 422)
      details = JSON.parse(response.body)["details"]?.try(&.as_a) || [] of JSON::Any
      details.any? { |d| d["message"].as_s.downcase.includes?("owner_id") }.should be_true

      # deletes a view
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      result = create_collection_view_via_http(doctype_id, "All")
      view_id = result[:data]["meta"]["id"].as_s

      response = call_api(HTTP::Request.new("DELETE", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}"))
      assert_http_status(response, 204)

      # returns a helpful 400 when POST targets a specific child id (the doubled-segment bug)
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      # A POST to `<parent>/collection_view/<id>` (even segment count) targets
      # a specific existing child document, not a collection — POST has no
      # meaning there. The error message must point the caller at the correct
      # child-collection URL rather than the opaque `cannot POST to doc`.
      request_body = %({"name": "All", "surface": "table"})
      response = call_api(HTTP::Request.new(
        "POST",
        "/Api/core/DocType/#{doctype_id}/collection_view/collection_view",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: request_body
      ))
      assert_http_status(response, 400)
      json = JSON.parse(response.body)
      message = json["error"].as_s
      # The error must mention POST in some form and reference the
      # collection URL pattern, so a confused client author can self-correct.
      message.should contain("POST")
      message.should contain("collection_view")
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # 4. RBAC + Lua ownership enforcement
  #
  # The Lua create hook reads ctx.actor.scope (the matched create-permission's
  # scope alias) to decide general vs personal:
  #   scope == "mine" → personal view, owner_id forced to ctx.actor.id
  #   scope == nil    → unrestricted create, owner_id left as sent (general or personal)
  #
  # These tests construct roles with scoped create permissions and inject them
  # via Fiber.current.auth_context so the HTTP layer enforces them.
  # ──────────────────────────────────────────────────────────────────────────
  describe "RBAC and ownership", tags: "db" do
    # Deterministic start state: every example in this block pins its own
    # principal below, but the reset keeps the block independent of whatever
    # fiber-local identity a previous example (or file) left behind.
    before_each do
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    end

    it "enforces owner_id and scope on create, list, update and delete" do
      # forces owner_id to the actor when create permission is scoped $mine
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      Fiber.current.auth_context = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm],
        "account_alice",
      )

      result = create_collection_view_via_http(doctype_id, "Personal Table")
      assert_http_status(result[:resp], 201)
      data = result[:data]["data"]
      data["owner_id"].as_s.should eq("iam.Account.account_alice")

      # forces owner_id to the actor when the create permission uses the bare child path
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      Fiber.current.auth_context = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm_bare("$mine"), cv_read_perm],
        "account_alice",
      )

      result = create_collection_view_via_http(doctype_id, "Personal Bare")
      assert_http_status(result[:resp], 201)
      data = result[:data]["data"]
      data["owner_id"].as_s.should eq("iam.Account.account_alice")

      # rejects a $mine caller trying to set owner_id to another account
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      cv_ensure_account("account_bob")
      Fiber.current.auth_context = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm, cv_account_read_perm],
        "account_alice",
      )

      body = %({"name": "Hijack", "surface": "table", "owner_id": "account_bob"})
      resp = call_api(HTTP::Request.new("POST", "/Api/core/DocType/#{doctype_id}/collection_view", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: body))
      assert_http_status(resp, 422)
      details = JSON.parse(resp.body)["details"]?.try(&.as_a) || [] of JSON::Any
      details.any? { |d| d["message"].as_s.downcase.includes?("owner") }.should be_true

      # leaves owner_id null when create permission is unrestricted (general view)
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      Fiber.current.auth_context = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm(nil), cv_read_perm],
        "account_alice",
      )

      result = create_collection_view_via_http(doctype_id, "Shared All")
      assert_http_status(result[:resp], 201)
      data = result[:data]["data"]
      data["owner_id"]?.try(&.as_s?).should be_nil

      # lists general views AND own personal views via combined $general + $mine read scope
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      # System creates one general view.
      create_collection_view_via_http(doctype_id, "Shared All")

      # Alice (scoped $mine create) creates one personal view.
      Fiber.current.auth_context = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm(["$mine", "$general"])],
        "account_alice",
      )
      create_collection_view_via_http(doctype_id, "Personal")

      # List returns general + alice's personal (but not bob's — bob's not created here).
      # The auto-seeded "All Records" general view is filtered out so this
      # test stays focused on the user-created views.
      response = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view"))
      assert_http_status(response, 200)
      items = JSON.parse(response.body)["data"].as_a
      names = items.reject { |v| v["data"]["name"].as_s == "All Records" }
        .map(&.["data"]["name"].as_s).sort!
      names.should eq(["Personal", "Shared All"])

      # hides other users' personal views via the combined read scope
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      create_collection_view_via_http(doctype_id, "Shared All")

      alice = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm(["$mine", "$general"])],
        "account_alice",
      )
      bob = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm(["$mine", "$general"])],
        "account_bob",
      )

      Fiber.current.auth_context = alice
      create_collection_view_via_http(doctype_id, "Alice Personal")

      Fiber.current.auth_context = bob
      create_collection_view_via_http(doctype_id, "Bob Personal")

      # Alice sees general + her own personal, NOT Bob's.
      # The auto-seeded "All Records" general view is filtered out so this
      # test stays focused on the user-created views.
      Fiber.current.auth_context = alice
      response = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view"))
      assert_http_status(response, 200)
      names = JSON.parse(response.body)["data"].as_a
        .reject { |v| v["data"]["name"].as_s == "All Records" }
        .map(&.["data"]["name"].as_s).sort!
      names.should eq(["Alice Personal", "Shared All"])

      # lets a $mine-scoped user update and delete only their own personal view
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      create_collection_view_via_http(doctype_id, "Shared All")

      alice = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm(["$mine", "$general"]),
         cv_update_perm("$mine"), cv_delete_perm("$mine")],
        "account_alice",
      )
      bob = cv_auth_with(
        [cv_doctype_read_perm, cv_create_perm("$mine"), cv_read_perm(["$mine", "$general"]),
         cv_update_perm("$mine"), cv_delete_perm("$mine")],
        "account_bob",
      )

      Fiber.current.auth_context = alice
      alice_view = create_collection_view_via_http(doctype_id, "Alice Personal")
      alice_view_id = alice_view[:data]["meta"]["id"].as_s

      Fiber.current.auth_context = alice
      patch_body = %({"config": {"columns": [{"key": "name"}]}})
      resp = call_api(HTTP::Request.new("PATCH", "/Api/core/DocType/#{doctype_id}/collection_view/#{alice_view_id}", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: patch_body))
      assert_http_status(resp, 200)

      # Bob cannot update Alice's view (403 → 404 non-disclosing).
      Fiber.current.auth_context = bob
      resp = call_api(HTTP::Request.new("PATCH", "/Api/core/DocType/#{doctype_id}/collection_view/#{alice_view_id}", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: patch_body))
      [403, 404].should contain(resp.status_code)

      # Bob cannot delete Alice's view.
      resp = call_api(HTTP::Request.new("DELETE", "/Api/core/DocType/#{doctype_id}/collection_view/#{alice_view_id}"))
      [403, 404].should contain(resp.status_code)

      # Alice can delete her own.
      Fiber.current.auth_context = alice
      resp = call_api(HTTP::Request.new("DELETE", "/Api/core/DocType/#{doctype_id}/collection_view/#{alice_view_id}"))
      assert_http_status(resp, 204)
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # 5. Definition-plane children of a readable doctype
  #
  # Reading a doctype implies reading its configuration: a role holding only
  # `read core.DocType.<name>` must list and read that doctype's
  # CollectionView / DocumentView children without a grant on
  # `core.DocType.CollectionView` itself (F04-03). Writes keep requiring
  # their own grant.
  # ──────────────────────────────────────────────────────────────────────────
  describe "definition-plane children of a readable doctype", tags: "db" do
    before_each do
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    end

    it "reads children with a doctype read grant and refuses writes or strangers" do
      # lists collection_view children for a caller holding only a read on the doctype
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      create_collection_view_via_http(doctype_id, "All")

      Fiber.current.auth_context = cv_auth_with(
        [Facet::RBAC::Permission.new(action: "read", domain: "core", path: [doctype_id.split('.', 2)[1]])],
        "account_clerk",
      )

      resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view?items=500"))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["data"].as_a.map(&.["data"]["name"].as_s).should contain("All")

      # reads one collection_view child for a caller holding only a read on the doctype
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id
      view_id = create_collection_view_via_http(doctype_id, "All")[:data]["meta"]["id"].as_s

      Fiber.current.auth_context = cv_auth_with(
        [Facet::RBAC::Permission.new(action: "read", domain: "core", path: [doctype_id.split('.', 2)[1]])],
        "account_clerk",
      )

      resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}"))
      assert_http_status(resp, 200)
      JSON.parse(resp.body)["data"]["name"].as_s.should eq("All")

      # still refuses create on collection_view without a create grant
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id

      Fiber.current.auth_context = cv_auth_with(
        [Facet::RBAC::Permission.new(action: "read", domain: "core", path: [doctype_id.split('.', 2)[1]])],
        "account_clerk",
      )

      body = %({"name": "Sneaky", "surface": "table"})
      resp = call_api(HTTP::Request.new("POST", "/Api/core/DocType/#{doctype_id}/collection_view", headers: HTTP::Headers{"Content-Type" => "application/json"}, body: body))
      assert_http_status(resp, 403)

      # keeps the non-disclosing answer for a caller with no grant on the doctype
      Fiber.current.auth_context = Facet::RBAC::AuthContext.system
      doctype_id = cv_create_test_doctype_id

      Fiber.current.auth_context = cv_auth_with(
        [Facet::RBAC::Permission.new(action: "read", domain: "core", path: ["OtherDoctype"])],
        "account_stranger",
      )

      # The parent row gate runs first and answers the non-disclosing 404 —
      # an unreachable parent is indistinguishable from a missing one.
      resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view"))
      assert_http_status(resp, 404)
    end
  end
end
