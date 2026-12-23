# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../../src/doctype"
require "../../src/mutation/client"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

# Seeds the doctypes used by the ETag specs — mirrors `server_spec.cr`'s helper
# but kept local so this file is self-contained.
private def seed_etag_doctypes : Nil
  with_db do |db|
    ensure_domain(db, "identity")
    defn = load_doctype_schema("identity.Person/definition.yml")
    create_doctype(defn)
  end
end

# Performs a GET with optional request headers (used to send `If-None-Match`).
private def get_with_headers(path : String, headers : Hash(String, String) = {} of String => String) : HTTP::Client::Response
  h = HTTP::Headers.new
  headers.each { |k, v| h[k] = v }
  request = HTTP::Request.new("GET", path, headers: h)
  call_api(request)
end

# Creates a Person via HTTP and returns its meta.id.
private def create_person_id(full_name : String, email : String) : String
  create_doc_id_http("identity", "Person", %({"full_name": "#{full_name}", "email": "#{email}", "date_of_birth": "1990-01-01"}))
end

# A permissionless authenticated caller — every read gate denies.
private def etag_no_access_ctx : Facet::RBAC::AuthContext
  role = Facet::RBAC::ActiveRole.new(
    role_id: "etag_no_access",
    visible_tags: Set{"default"},
    permissions: [] of Facet::RBAC::Permission,
  )
  Facet::RBAC::AuthContext.authenticated("01ETAGNOACCESS", role)
end

# A reader role on identity.Person with optional extra actions. The role id
# stays constant so a fingerprint change comes only from the permissions.
private def etag_person_reader_ctx(extra_actions : Array(String) = [] of String) : Facet::RBAC::AuthContext
  permissions = ["read"].concat(extra_actions).map do |action|
    Facet::RBAC::Permission.new(action: action, domain: "identity", path: ["Person"])
  end
  role = Facet::RBAC::ActiveRole.new(
    role_id: "etag_reader",
    visible_tags: Set{"default"},
    permissions: permissions,
  )
  Facet::RBAC::AuthContext.authenticated("01ETAGREADER", role)
end

# A reader role holding a single scoped read line on `on` (a qualified
# `domain.Doctype`) with the given scope aliases.
private def etag_scoped_reader_ctx(
  account_id : String,
  on : String,
  scopes : Array(String),
) : Facet::RBAC::AuthContext
  parts = on.split('.')
  permission = Facet::RBAC::Permission.new(
    action: "read",
    domain: parts[0],
    path: parts[1..],
    scope: scopes,
  )
  role = Facet::RBAC::ActiveRole.new(
    role_id: "etag_scoped_reader",
    visible_tags: Set{"default"},
    permissions: [permission],
  )
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

private def etag_reset_scenario : Nil
  with_db do |db|
    db.exec("TRUNCATE #{SeededBaseline::TABLES.join(", ")} RESTART IDENTITY CASCADE")
  end
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

describe "HTTP ETag — single-document reads", tags: "db" do
  before_each { seed_etag_doctypes }

  it "checks single-document ETags, revalidation, permission changes, mutations, reprojection and selections" do

    # checks one-request single-document ETag cases
    # emits an ETag header on 200
    doc_id = create_person_id("EtagOne", "etag-one@test.com")
    resp = get_with_headers("/Api/identity/Person/#{doc_id}")
    assert_http_status(resp, 200)
    etag = resp.headers["ETag"]?
    etag.should_not be_nil
    etag.as(String).starts_with?('"').should be_true
    body = JSON.parse(resp.body)
    etag.as(String).should contain(body["meta"]["mid"].as_s)
    # returns 200 with body on non-matching If-None-Match
    doc_id = create_person_id("EtagThree", "etag-three@test.com")
    resp = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => "\"stale-value\""})
    assert_http_status(resp, 200)
    resp.body.size.should be > 0
    # returns 304 on If-None-Match: *
    doc_id = create_person_id("EtagFour", "etag-four@test.com")
    resp = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => "*"})
    assert_http_status(resp, 304)

    # checks single-document revalidation cases
    etag_reset_scenario
    seed_etag_doctypes
    # returns 304 on matching If-None-Match
    doc_id = create_person_id("EtagTwo", "etag-two@test.com")
    first = get_document_http("identity", "Person", doc_id)
    etag = first.headers["ETag"]
    second = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => etag})
    assert_http_status(second, 304)
    second.body.should eq("")
    second.headers["ETag"]?.should eq(etag)
    # sets Cache-Control: private, no-store on 200 and 304
    doc_id = create_person_id("EtagCachePolicy", "etag-cache-policy@test.com")
    first = get_document_http("identity", "Person", doc_id)
    assert_http_status(first, 200)
    first.headers["Cache-Control"]?.should eq("private, no-store")
    etag = first.headers["ETag"]
    second = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => etag})
    assert_http_status(second, 304)
    second.headers["Cache-Control"]?.should eq("private, no-store")
    # accepts a weak validator (W/ prefix) from the client
    doc_id = create_person_id("EtagSix", "etag-six@test.com")
    first = get_document_http("identity", "Person", doc_id)
    etag = first.headers["ETag"]
    raw = etag.gsub(/^"|"$/, "")
    validator = "W/\"#{raw}\""
    second = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => validator})
    assert_http_status(second, 304)

    # returns 403, not 304, for an unauthorized caller sending If-None-Match
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("EtagNoAccess", "etag-no-access@test.com")
    authorized = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person/#{doc_id}"),
      etag_person_reader_ctx,
    )
    assert_http_status(authorized, 200)
    etag = authorized.headers["ETag"]

    star = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person/#{doc_id}", headers: HTTP::Headers{"If-None-Match" => "*"}),
      etag_no_access_ctx,
    )
    assert_http_status(star, 403)

    tagged = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person/#{doc_id}", headers: HTTP::Headers{"If-None-Match" => etag}),
      etag_no_access_ctx,
    )
    assert_http_status(tagged, 403)

    # rotates the validator when the role's effective permissions change
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("EtagPermChange", "etag-perm-change@test.com")
    before_ctx = etag_person_reader_ctx
    after_ctx = etag_person_reader_ctx(["create"])

    first = call_api_as(HTTP::Request.new("GET", "/Api/identity/Person/#{doc_id}"), before_ctx)
    assert_http_status(first, 200)
    etag_before = first.headers["ETag"]

    second = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person/#{doc_id}", headers: HTTP::Headers{"If-None-Match" => etag_before}),
      after_ctx,
    )
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)

    # changes the ETag after a mutation (PATCH)
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("EtagFive", "etag-five@test.com")
    before = get_document_http("identity", "Person", doc_id)
    etag_before = before.headers["ETag"]

    patch_document_http("identity", "Person", doc_id, %({"full_name": "EtagFivePatched"}))

    after = get_document_http("identity", "Person", doc_id)
    assert_http_status(after, 200)
    after.headers["ETag"].should_not eq(etag_before)

    # rotates the validator after a derived-column back-fill (no document mutation)
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("EtagReproj", "etag-reproj@test.com")
    first = get_document_http("identity", "Person", doc_id)
    etag_before = first.headers["ETag"]

    # A reproject run touches the definition row once; the document's own
    # state does not move, yet the validator must — the response body
    # (meta.display_name) is derived from the definition.
    with_db do |db|
      result = Facet::Doctype::Reproject.call(db, "identity.Person", workers: 1, channel_cap: 4) { |_| }
      result.should be_a(Facet::Doctype::Reproject::Result)
    end

    revalidated = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => etag_before})
    assert_http_status(revalidated, 200)

    etag_after = get_document_http("identity", "Person", doc_id).headers["ETag"]
    etag_after.should_not eq(etag_before)

    # checks full and selected document ETag isolation
    etag_reset_scenario
    seed_etag_doctypes
    # does not return 304 for a selected read using the full-document ETag
    doc_id = create_person_id("EtagSelectFull", "etag-select-full@test.com")
    first = get_with_headers("/Api/identity/Person/#{doc_id}")
    assert_http_status(first, 200)
    etag = first.headers["ETag"]
    second = get_with_headers("/Api/identity/Person/#{doc_id}?select=full_name", {"If-None-Match" => etag})
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag)
    JSON.parse(second.body)["data"].as_h.keys.should eq(["full_name"])
    # does not return 304 for a full read using a selected-document ETag
    doc_id = create_person_id("EtagSelectSub", "etag-select-sub@test.com")
    first = get_with_headers("/Api/identity/Person/#{doc_id}?select=full_name")
    assert_http_status(first, 200)
    etag = first.headers["ETag"]
    second = get_with_headers("/Api/identity/Person/#{doc_id}", {"If-None-Match" => etag})
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag)
    JSON.parse(second.body)["data"].as_h.keys.size.should be > 1

    # revalidates a selected read with its own canonical ETag
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("EtagSelectCanon", "etag-select-canon@test.com")
    first = get_with_headers("/Api/identity/Person/#{doc_id}?select=full_name,email")
    assert_http_status(first, 200)
    etag = first.headers["ETag"]

    same = get_with_headers(
      "/Api/identity/Person/#{doc_id}?select=email,full_name",
      {"If-None-Match" => etag},
    )
    assert_http_status(same, 304)

    different = get_with_headers(
      "/Api/identity/Person/#{doc_id}?select=full_name",
      {"If-None-Match" => etag},
    )
    assert_http_status(different, 200)
  end
end

# ── Write responses ────────────────────────────────────────────────────
#
# A write produces a new projection `state`, so the write response must
# carry the fresh validator. The header matches the `meta.mid` in the
# body and the ETag the next GET returns.

# Seeds `identity.EtagOrder` — an aggregate root with an `items` child and
# one `touch` action. One doctype exercises every document write branch of
# `write_result` over the API: flat create, compound create, PATCH, action.
private def seed_etag_write_doctypes : Nil
  with_db do |db|
    ensure_domain(db, "identity")
    Facet::Doctype::DefinitionStore.cache.clear
    script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.touch(ctx, args)
        ctx.root.note = args.note
      end
      return export
    LUA
    parent = %({"doctype": "EtagOrder", "domain": "identity", "aggregate_root": true, "search": "{{ display_name }}",
                "fields": {"name": {"type": "string"}, "note": {"type": "string"}},
                "children": {"items": {"doctype": "EtagItem", "collection": true}},
                "actions": {"touch": {"args": {"note": {"type": "string", "required": true}}}},
                "script": #{script.to_json}})
    result = Facet::Document::Create.call(db, "core", "DocType", parent, Facet::RBAC::AuthContext.system)
    result.should be_a(Facet::Document::Create::Result)
    child = %({"doctype": "EtagItem", "domain": "identity", "aggregate_root": false, "member_of": "EtagOrder",
               "fields": {"label": {"type": "string"}}})
    result = Facet::Document::Create.call(db, "core", "DocType", child, Facet::RBAC::AuthContext.system)
    result.should be_a(Facet::Document::Create::Result)
  end
end

describe "HTTP ETag — write responses", tags: "db" do
  before_each do
    seed_etag_write_doctypes
    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
  end

  it "checks create, PATCH, action and doctype PUT response ETags and refuses If-Match" do

    # checks create response ETag cases
    # carries an ETag on a create response, containing meta.mid
    resp = call_api(HTTP::Request.new("POST", "/Api/identity/EtagOrder", body: %({"name": "Order1"})))
    assert_http_status(resp, 201)
    etag = resp.headers["ETag"]?
    etag.should_not be_nil
    body = JSON.parse(resp.body)
    etag.as(String).should contain(body["meta"]["mid"].as_s)
    # carries an ETag on a compound create response, containing meta.mid
    resp = call_api(HTTP::Request.new("POST", "/Api/identity/EtagOrder", body: %({"$content": {"name": "Order2"}, "$children": {"items": [{"label": "A"}]}})))
    assert_http_status(resp, 201)
    etag = resp.headers["ETag"]?
    etag.should_not be_nil
    body = JSON.parse(resp.body)
    etag.as(String).should contain(body["meta"]["mid"].as_s)

    # checks PATCH and action response ETag cases
    etag_reset_scenario
    seed_etag_write_doctypes
    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    # carries an ETag on a PATCH response, containing meta.mid and equal to the next GET's validator
    doc_id = create_doc_id_http("identity", "EtagOrder", %({"name": "Order3"}))
    resp = call_api(HTTP::Request.new("PATCH", "/Api/identity/EtagOrder/#{doc_id}", body: %({"name": "Order3Patched"})))
    assert_http_status(resp, 200)
    etag = resp.headers["ETag"]?
    etag.should_not be_nil
    body = JSON.parse(resp.body)
    etag.as(String).should contain(body["meta"]["mid"].as_s)
    after = get_document_http("identity", "EtagOrder", doc_id)
    assert_http_status(after, 200)
    after.headers["ETag"].should eq(etag.as(String))
    # carries an ETag on an action response, containing meta.mid and equal to the next GET's validator
    doc_id = create_doc_id_http("identity", "EtagOrder", %({"name": "Order4"}))
    resp = call_api(HTTP::Request.new("POST", "/Api/identity/EtagOrder/#{doc_id}/touch", body: %({"note": "touched"})))
    assert_http_status(resp, 200)
    etag = resp.headers["ETag"]?
    etag.should_not be_nil
    body = JSON.parse(resp.body)
    etag.as(String).should contain(body["meta"]["mid"].as_s)
    after = get_document_http("identity", "EtagOrder", doc_id)
    assert_http_status(after, 200)
    after.headers["ETag"].should eq(etag.as(String))

    # refuses a PATCH carrying If-Match — the precondition is not implemented
    etag_reset_scenario
    seed_etag_write_doctypes
    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    doc_id = create_doc_id_http("identity", "EtagOrder", %({"name": "OrderIfMatch"}))

    # The handler refuses the header before any route runs (F02-N2): the
    # stale precondition never silently passes, and the write never lands.
    resp = patch_document_http("identity", "EtagOrder", doc_id,
      %({"name": "OrderIfMatchPatched"}),
      HTTP::Headers{"If-Match" => "\"00000000000000000000000000\""})
    assert_http_status(resp, 400)
    JSON.parse(resp.body)["error"].as_s.should eq("If-Match is not supported by this server")

    after = get_document_http("identity", "EtagOrder", doc_id)
    assert_http_status(after, 200)
    JSON.parse(after.body)["data"]["name"].as_s.should eq("OrderIfMatch")

    # carries an ETag on a doctype PUT response, equal to mid and the next GET's validator
    etag_reset_scenario
    seed_etag_write_doctypes
    Fiber.current.auth_context = Facet::RBAC::AuthContext.system
    with_db do |db|
      ensure_domain(db, "identity")
      # The flat document routes resolve the container doctype definition;
      # this spec's other examples never touch core.DocType, so the suite's
      # baseline does not guarantee it is seeded here.
      Facet::Doctype::Seed.ensure_doctype_definition(db, "core", "DocType")
    end
    body = %({"doctype": "EtagDef", "domain": "identity", "schema_version": 1,
              "aggregate_root": true, "search": "{{ display_name }}",
              "fields": {"name": {"type": "string"}}})
    created = create_doctype_http(body)
    assert_http_status(created, 201)
    doctype_id = JSON.parse(created.body)["meta"]["id"].as_s

    updated = call_api(HTTP::Request.new("PUT", "/Api/core/DocType/#{doctype_id}", body: %({"doctype": "EtagDef", "domain": "identity", "schema_version": 1,
              "aggregate_root": true, "search": "{{ display_name }}",
              "fields": {"name": {"type": "string"}, "note": {"type": "string"}}})))
    assert_http_status(updated, 200)
    etag = updated.headers["ETag"]?
    etag.should_not be_nil
    # The definition document's validator joins the row's new state (the
    # mutation id) with the meta-doctype definition row's state.
    etag.as(String).should contain(JSON.parse(updated.body)["mid"].as_s)

    after = get_document_http("core", "DocType", doctype_id)
    assert_http_status(after, 200)
    after.headers["ETag"].should eq(etag)
  end
end

describe "HTTP ETag — collection reads", tags: "db" do
  before_each { seed_etag_doctypes }

  it "checks collection ETags, 304s, cache headers, permission and scope rotation, mutations and filters" do

    # emits an ETag header on 200
    create_person_id("ListEtag1", "list-etag-1@test.com")
    create_person_id("ListEtag2", "list-etag-2@test.com")

    resp = list_documents_http("identity", "Person")
    assert_http_status(resp, 200)
    etag = resp.headers["ETag"]?
    etag.should_not be_nil
    # Collection ETag is `<role>:<scope>:<request_digest>:<version_tag>` — four colon-separated parts.
    etag.as(String).gsub(/^"|"$/, "").split(':').size.should be >= 4

    # returns 304 on matching If-None-Match (skips body)
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtag3", "list-etag-3@test.com")
    first = list_documents_http("identity", "Person")
    etag = first.headers["ETag"]

    second = list_with_if_none_match("identity", "Person", etag)
    assert_http_status(second, 304)
    second.body.should eq("")
    second.headers["ETag"]?.should eq(etag)

    # returns 304 on If-None-Match: *
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtag4", "list-etag-4@test.com")
    resp = get_with_headers("/Api/identity/Person", {"If-None-Match" => "*"})
    assert_http_status(resp, 304)

    # sets Cache-Control: private, no-store on 200 and 304
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtagCachePolicy", "list-etag-cache-policy@test.com")
    first = list_documents_http("identity", "Person")
    assert_http_status(first, 200)
    first.headers["Cache-Control"]?.should eq("private, no-store")

    second = list_with_if_none_match("identity", "Person", first.headers["ETag"])
    assert_http_status(second, 304)
    second.headers["Cache-Control"]?.should eq("private, no-store")

    # returns 403, not 304, for an unauthorized caller sending If-None-Match
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtagNoAccess", "list-etag-no-access@test.com")
    authorized = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person"),
      etag_person_reader_ctx,
    )
    assert_http_status(authorized, 200)
    etag = authorized.headers["ETag"]

    star = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person", headers: HTTP::Headers{"If-None-Match" => "*"}),
      etag_no_access_ctx,
    )
    assert_http_status(star, 403)

    tagged = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person", headers: HTTP::Headers{"If-None-Match" => etag}),
      etag_no_access_ctx,
    )
    assert_http_status(tagged, 403)

    # changes the collection ETag when the role's effective permissions change
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtagPermChange", "list-etag-perm-change@test.com")
    before_ctx = etag_person_reader_ctx
    after_ctx = etag_person_reader_ctx(["create"])

    first = call_api_as(HTTP::Request.new("GET", "/Api/identity/Person"), before_ctx)
    assert_http_status(first, 200)
    etag_before = first.headers["ETag"]

    second = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person", headers: HTTP::Headers{"If-None-Match" => etag_before}),
      after_ctx,
    )
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)

    # rotates the collection validator when the caller's organizational unit changes
    etag_reset_scenario
    seed_etag_doctypes
    account_id = "01ETAGSCOPEUA"
    domain, doctype = with_db do |db|
      ensure_domain(db, "iam")
      ensure_iam_account(db, account_id)
      result = Facet::Document::Update.call(
        db, "iam", "Account", account_id,
        %({"organizational_unit": "engineering"}),
        Facet::RBAC::AuthContext.system,
      )
      result.should be_a(Facet::Document::Update::Result)

      built_domain, built_doctype = build_agg_doctype(
        db,
        "identity",
        %({"name": {"type": "string"}, "ou": {"type": "string"}}),
        %({"own_ou": {"where": {"ou": "$organizational_unit"}}}),
      )
      expect_create_success(Facet::Document::Create.call(
        db, built_domain, built_doctype, %({"name": "EngDoc", "ou": "/engineering/"}),
        Facet::RBAC::AuthContext.system,
      ))
      expect_create_success(Facet::Document::Create.call(
        db, built_domain, built_doctype, %({"name": "SalesDoc", "ou": "/sales/"}),
        Facet::RBAC::AuthContext.system,
      ))
      {built_domain, built_doctype}
    end
    ctx = etag_scoped_reader_ctx(account_id, "#{domain}.#{doctype}", ["$own_ou"])

    first = call_api_as(HTTP::Request.new("GET", "/Api/#{domain}/#{doctype}"), ctx)
    assert_http_status(first, 200)
    etag_before = first.headers["ETag"]
    JSON.parse(first.body)["data"].as_a.map(&.["data"]["name"].as_s).should eq(["EngDoc"])

    with_db do |db|
      result = Facet::Document::Update.call(
        db, "iam", "Account", account_id,
        %({"organizational_unit": "sales"}),
        Facet::RBAC::AuthContext.system,
      )
      result.should be_a(Facet::Document::Update::Result)
    end

    second = call_api_as(
      HTTP::Request.new("GET", "/Api/#{domain}/#{doctype}", headers: HTTP::Headers{"If-None-Match" => etag_before}),
      ctx,
    )
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)
    JSON.parse(second.body)["data"].as_a.map(&.["data"]["name"].as_s).should eq(["SalesDoc"])

    # rotates the collection validator when domain-editor membership changes
    etag_reset_scenario
    seed_etag_doctypes
    account_id = "01ETAGSCOPEDOM"
    with_db do |db|
      restore_seeded_baseline(db)
      ensure_domain(db, "etagcrm")
      ensure_iam_account(db, account_id)
      expect_create_success(Facet::Document::Create.call(
        db, "core", "DocType",
        %({"doctype": "Widget", "domain": "etagcrm", "schema_version": 1, "search": "{{ name }}", "fields": {"name": {"type": "string"}}}),
        Facet::RBAC::AuthContext.system,
      ))
    end
    ctx = etag_scoped_reader_ctx(account_id, "core.DocType", ["$domain_editor"])

    first = call_api_as(HTTP::Request.new("GET", "/Api/core/DocType"), ctx)
    assert_http_status(first, 200)
    etag_before = first.headers["ETag"]
    JSON.parse(first.body)["data"].as_a.none? { |row| row["meta"]["id"].as_s == "etagcrm.Widget" }.should be_true

    with_db do |db|
      expect_create_success(Facet::Document::Create.call(
        db, "core", "DomainEditor",
        %({"account": "iam.Account.#{account_id}", "domain": "etagcrm"}),
        Facet::RBAC::AuthContext.system,
      ))
    end

    second = call_api_as(
      HTTP::Request.new("GET", "/Api/core/DocType", headers: HTTP::Headers{"If-None-Match" => etag_before}),
      ctx,
    )
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)
    JSON.parse(second.body)["data"].as_a.any? { |row| row["meta"]["id"].as_s == "etagcrm.Widget" }.should be_true

    # keeps the 304 shortcut for an unscoped caller
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtagUnscoped", "list-etag-unscoped@test.com")
    ctx = etag_person_reader_ctx

    first = call_api_as(HTTP::Request.new("GET", "/Api/identity/Person"), ctx)
    assert_http_status(first, 200)
    etag = first.headers["ETag"]

    second = call_api_as(
      HTTP::Request.new("GET", "/Api/identity/Person", headers: HTTP::Headers{"If-None-Match" => etag}),
      ctx,
    )
    assert_http_status(second, 304)
    second.headers["ETag"].should eq(etag)

    # changes the ETag after a document is created
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtag5", "list-etag-5@test.com")
    first = list_documents_http("identity", "Person")
    etag_before = first.headers["ETag"]

    create_person_id("ListEtag6", "list-etag-6@test.com")
    second = list_documents_http("identity", "Person")
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)

    # changes the ETag after a document is updated
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("ListEtag7", "list-etag-7@test.com")
    first = list_documents_http("identity", "Person")
    etag_before = first.headers["ETag"]

    patch_document_http("identity", "Person", doc_id, %({"full_name": "ListEtag7Patched"}))
    second = list_documents_http("identity", "Person")
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)

    # changes the ETag after a document is soft-deleted (tombstone path)
    etag_reset_scenario
    seed_etag_doctypes
    doc_id = create_person_id("ListEtag8", "list-etag-8@test.com")
    first = list_documents_http("identity", "Person")
    etag_before = first.headers["ETag"]

    delete_document_http("identity", "Person", doc_id)
    second = list_documents_http("identity", "Person")
    assert_http_status(second, 200)
    second.headers["ETag"].should_not eq(etag_before)

    # rotates the collection validator after a derived-column back-fill
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtagReproj", "list-etag-reproj@test.com")
    first = list_documents_http("identity", "Person")
    etag_before = first.headers["ETag"]

    # The reproject run touches the definition row once; no document row
    # changed, but the listing's version tag folds the definition row's
    # updated_at in, so the cache must revalidate.
    with_db do |db|
      result = Facet::Doctype::Reproject.call(db, "identity.Person", workers: 1, channel_cap: 4) { |_| }
      result.should be_a(Facet::Doctype::Reproject::Result)
    end

    revalidated = list_with_if_none_match("identity", "Person", etag_before)
    assert_http_status(revalidated, 200)

    # produces a different ETag for different page/items parameters
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtag9a", "list-etag-9a@test.com")
    create_person_id("ListEtag9b", "list-etag-9b@test.com")

    page1 = list_documents_http("identity", "Person", "page=1&items=1")
    page2 = list_documents_http("identity", "Person", "page=2&items=1")
    assert_http_status(page1, 200)
    assert_http_status(page2, 200)
    page1.headers["ETag"].should_not eq(page2.headers["ETag"])

    # produces the same ETag for equivalent filter sets sent in different key orders
    etag_reset_scenario
    seed_etag_doctypes
    create_person_id("ListEtag10a", "list-etag-10a@test.com")
    create_person_id("ListEtag10b", "list-etag-10b@test.com")

    # The inverted filter order must produce one stable request digest.
    resp_ab = list_documents_http("identity", "Person", "filters[full_name__match]=Etag10&sort=full_name")
    resp_ba = list_documents_http("identity", "Person", "sort=full_name&filters[full_name__match]=Etag10")
    assert_http_status(resp_ab, 200)
    assert_http_status(resp_ba, 200)
    resp_ab.headers["ETag"].should eq(resp_ba.headers["ETag"])
  end
end

describe "HTTP error responses — cache headers", tags: "db" do
  before_each { seed_etag_doctypes }

  # Browsers may store a 404/410 response without any explicit header
  # (RFC 9111 — both are cacheable by default), so every error response
  # must carry `Cache-Control: no-store` — a cached tombstone would
  # outlive the data behind it.
  it "sets Cache-Control no-store on tombstone 410 and 404 responses" do

    # sets Cache-Control: no-store on a tombstone 410 (read route)
    doc_id = create_person_id("CacheGone", "cache-gone@test.com")
    delete_document_http("identity", "Person", doc_id)

    resp = get_document_http("identity", "Person", doc_id)
    assert_http_status(resp, 410)
    resp.headers["Cache-Control"]?.should eq("no-store")
    resp.headers["X-Document-Deleted"]?.should eq("true")

    # The tombstone body carries the surviving label and deletion timestamp
    # so the UI renders the deleted reference by name instead of id.
    body = JSON.parse(resp.body)
    body["display_name"].as_s.should eq("CacheGone")
    body["deleted_at"].as_s.should_not be_nil

    # sets Cache-Control: no-store on a 404 (read route)
    etag_reset_scenario
    seed_etag_doctypes
    resp = get_document_http("identity", "Person", "identity.Person.cache404")
    assert_http_status(resp, 404)
    resp.headers["Cache-Control"]?.should eq("no-store")
  end
end

describe "HTTP error responses — unmatched routes" do
  it "sets Cache-Control: no-store on an unmatched route" do
    # A path no route matches falls through to the JSON 404 handler; it
    # must not be cacheable either.
    resp = get_with_headers("/definitely-not-a-route")
    assert_http_status(resp, 404)
    resp.headers["Cache-Control"]?.should eq("no-store")
  end
end

describe "HTTP ETag — collection reads in preview mode", tags: "db" do
  # Regression: a preview principal reaching the collection list route used
  # to raise TypeCastError in `Caching.role_fingerprint` (cast to
  # `Principal::Real`). The fingerprint must cover the preview variant so
  # the list renders and the validator round-trips to a 304.
  it "serves preview collection lists with ETag isolation between preview accounts" do

    # serves a collection list to a preview principal and 304s on the same capability
    draft = seed_preview_etag_draft

    first = call_api_as(
      HTTP::Request.new("GET", "/Api/#{draft}/Widget"),
      Facet::RBAC::AuthContext.preview("account_preview", draft),
    )
    assert_http_status(first, 200)
    etag = first.headers["ETag"]?
    etag.should_not be_nil

    second = call_api_as(
      HTTP::Request.new("GET", "/Api/#{draft}/Widget", headers: HTTP::Headers{"If-None-Match" => etag.not_nil!}),
      Facet::RBAC::AuthContext.preview("account_preview", draft),
    )
    assert_http_status(second, 304)
    second.headers["ETag"]?.should eq(etag)

    # does not serve a preview 304 to a different preview account
    etag_reset_scenario
    draft = seed_preview_etag_draft

    first = call_api_as(
      HTTP::Request.new("GET", "/Api/#{draft}/Widget"),
      Facet::RBAC::AuthContext.preview("account_a", draft),
    )
    assert_http_status(first, 200)

    other = call_api_as(
      HTTP::Request.new("GET", "/Api/#{draft}/Widget", headers: HTTP::Headers{"If-None-Match" => first.headers["ETag"]}),
      Facet::RBAC::AuthContext.preview("account_b", draft),
    )
    assert_http_status(other, 200)
  end
end

# ── Internal helpers ─────────────────────────────────────────────────

private def list_with_if_none_match(domain : String, doc_type : String, etag : String) : HTTP::Client::Response
  get_with_headers("/Api/#{domain}/#{doc_type}", {"If-None-Match" => etag})
end

# Seeds the core doctype definitions, an empty draft domain, a Widget
# doctype under the draft, and one Widget document. Returns the draft
# domain id — the value a preview-session token carries as
# `preview_domain`.
private def seed_preview_etag_draft : String
  with_db do |db|
    restore_seeded_baseline(db)
  end
  draft = create_draft_via_api
  with_db do |db|
    # The draft's doctype definition is written directly via
    # `Mutation::Client` — the same pattern the draft-domain specs use,
    # because the draft domain's `_` prefix fails `Doctype::Create`'s
    # domain-name regex.
    Facet::Mutation::Client.create(
      db, "core", "DocType",
      doc_id: "#{draft}.Widget",
      content: %({"doctype": "Widget", "domain": "#{draft}", "schema_version": 1, "fields": {"name": {"type": "string"}}}),
      actioner_id: "system:test",
    )
    Facet::Doctype::DefinitionStore.invalidate("#{draft}.Widget")
  end
  create_doc_id_http(draft, "Widget", %({"name": "w1"}))
  draft
end
