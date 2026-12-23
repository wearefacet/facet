# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "../spec_helper"
require "../../src/http/server"
require "../../src/document"
require "../../src/mutation/client"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

# HTTP contract of the cross-doctype search endpoint
# (`GET|QUERY /Api/:domain/search` and `GET|QUERY /Api/search`).
#
# The endpoint reads live doctype definitions and joins one ranked branch
# per contributing doctype (read grant; the corpus is the rendered `search`
# template, or the staged folded display_name fallback for a template-less
# doctype, B-115), and resolves composition children to their aggregate
# root. Every document in
# these specs is created through the normal mutation API, so the `search`
# corpus is computed by the real projection trigger. Doctypes and domains
# get unique names per example — the fiber-local definition cache persists
# across examples, and unique ids never serve a stale entry.
#
# The auth-context specs pin an `RBAC::AuthContext` on the fiber with
# `call_api_as` — the same harness surface the RBAC specs use.

private def build_doctype(domain : String, doctype : String, extra : String = "") : String
  %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true,
     "display_name": "{{ name }}", "search": "{{ name }}",
     "fields": {"name": {"type": "string"}, "owner_id": {"type": "string"}},
     "scopes": {"mine": {"where": {"owner_id": "$self"}}}#{extra}})
end

private def build_child_doctype(domain : String, doctype : String, member_of : String, with_search : Bool = true, extra : String = "") : String
  search = with_search ? %("search": "{{ label }}",) : ""
  %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": false,
     "member_of": "#{member_of}", "display_name": "{{ label }}", #{search}
     "fields": {"label": {"type": "string"}}#{extra}})
end

private def create_doctype_expect_ok(definition : String) : Nil
  with_db do |db|
    result = Facet::Document::Create.call(db, "core", "DocType", definition, Facet::RBAC::AuthContext.system)
    unless result.is_a?(Facet::Document::Create::Result)
      STDERR.puts "doctype create failed: #{result.message} for #{definition}"
    end
    result.should be_a(Facet::Document::Create::Result)
  end
end

private def create_search_doc(domain : String, doctype : String, name : String, owner_id : String? = nil) : String
  with_db do |db|
    content = {"name" => JSON::Any.new(name)}
    content["owner_id"] = JSON::Any.new(owner_id) if owner_id
    result = Facet::Document::Create.call(db, domain, doctype, content.to_json, Facet::RBAC::AuthContext.system)
    result.should be_a(Facet::Document::Create::Result)
    result.as(Facet::Document::Create::Result).projection.id
  end
end

private def create_search_child(domain : String, doctype : String, label : String, parent_id : String) : String
  with_db do |db|
    result = Facet::Document::Create.call(
      db, domain, doctype, %({"label": "#{label}"}), Facet::RBAC::AuthContext.system,
      meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
    )
    result.should be_a(Facet::Document::Create::Result)
    result.as(Facet::Document::Create::Result).projection.id
  end
end

private def get_search(path : String, body : String? = nil) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  request = HTTP::Request.new("GET", path, headers, body: body)
  call_api(request)
end

private def get_search_request(path : String) : HTTP::Request
  HTTP::Request.new("GET", path, headers: HTTP::Headers{"Content-Type" => "application/json"})
end

private def query_search(path : String, body : String? = nil, content_type : String? = "application/json") : HTTP::Client::Response
  h = HTTP::Headers.new
  h["Content-Type"] = content_type if content_type
  request = HTTP::Request.new("QUERY", path, headers: h, body: body)
  call_api(request)
end

# Every value node of a parsed response must carry no document content —
# the search surface returns labels only.
private def assert_no_content_key(node : JSON::Any) : Nil
  if obj = node.as_h?
    obj.keys.should_not contain("content")
    obj.each_value { |v| assert_no_content_key(v) }
  elsif arr = node.as_a?
    arr.each { |v| assert_no_content_key(v) }
  end
end

private def search_page_hits(body : JSON::Any) : Array(JSON::Any)
  groups = body["data"].as_a
  groups.each do |group|
    group["hits"].as_a.size.should be <= Facet::Search::PER_DOCTYPE_CAP
  end
  hits = groups.flat_map(&.["hits"].as_a)
  hits.size.should be <= Facet::Search::OVERALL_CAP
  hits
end

# ── Transport pair ────────────────────────────────────────────────────────

describe "Search endpoint — transport pair", tags: "db" do
  it "searches one domain from the query string" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    doc_id = create_search_doc(domain, doctype, "Alpha Widget")

    resp = get_search("/Api/#{domain}/search?q=alpha")
    assert_http_status(resp, 200)

    body = parse_body(resp)
    body["meta"]["q"].as_s.should eq("alpha")
    body["meta"]["scope"].as_s.should eq("domain")
    body["meta"]["count"].raw.should be_a(Int64 | Int32)
    body["meta"]["next_cursor"].raw.should be_nil
    groups = body["data"].as_a
    groups.size.should eq(1)
    groups.first["domain"].as_s.should eq(domain)
    groups.first["doctype"].as_s.should eq(doctype)
    hits = groups.first["hits"].as_a
    hits.size.should eq(1)
    hits.first["id"].as_s.should eq(doc_id)
    hits.first["display_name"].as_s.should eq("Alpha Widget")
    hits.first["root_doctype"].as_s.should eq(doctype)
    hits.first["root_id"].as_s.should eq(doc_id)
    hits.first["child_label"].raw.should be_nil
    assert_no_content_key(body)
  end

  it "merges a JSON body on GET with the query string winning" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    create_search_doc(domain, doctype, "Bravo Body")
    create_search_doc(domain, doctype, "Charlie Query")

    # Query string q=charlie wins over the body's q=bravo.
    resp = get_search("/Api/#{domain}/search?q=charlie", %({"q": "bravo"}))
    assert_http_status(resp, 200)
    names = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a.map(&.["display_name"].as_s))
    names.should contain("Charlie Query")
    names.should_not contain("Bravo Body")

    # Body-only GET merge works too.
    resp = get_search("/Api/#{domain}/search", %({"q": "bravo"}))
    assert_http_status(resp, 200)
    names = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a.map(&.["display_name"].as_s))
    names.should contain("Bravo Body")
  end

  it "reads q from the QUERY body and rejects query-string parameters with 422" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    create_search_doc(domain, doctype, "Delta Query")

    resp = query_search("/Api/#{domain}/search", %({"q": "delta"}))
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(1)
    resp.headers["Accept-Query"]?.should eq("application/json")

    resp = query_search("/Api/#{domain}/search?q=delta", %({"q": "delta"}))
    assert_http_status(resp, 422)
  end

  it "rejects a non-JSON QUERY media type with 415 and a non-object body with 422" do
    domain = "d#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }

    resp = query_search("/Api/#{domain}/search", %({"q": "x"}), content_type: "text/plain")
    assert_http_status(resp, 415)

    resp = query_search("/Api/#{domain}/search", %([1, 2]))
    assert_http_status(resp, 422)
  end

  it "answers 200 with an empty result for a short or missing q" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    create_search_doc(domain, doctype, "Echo Document")

    resp = get_search("/Api/#{domain}/search?q=e")
    assert_http_status(resp, 200)
    body = parse_body(resp)
    body["data"].as_a.size.should eq(0)
    body["meta"]["count"].raw.should eq(0)

    resp = get_search("/Api/#{domain}/search")
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)

    resp = query_search("/Api/#{domain}/search", %({}))
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)
  end

  it "rejects an invalid cursor on GET and QUERY" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    create_search_doc(domain, doctype, "Alpha Widget")

    get = get_search("/Api/#{domain}/search?q=alpha&cursor=bad")
    assert_http_status(get, 422)

    query = query_search("/Api/#{domain}/search", %({"q": "alpha", "cursor": 12}))
    assert_http_status(query, 422)
  end

  it "requires wire v2 and rejects more than five progress positions" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    create_search_doc(domain, doctype, "Alpha Widget")
    scope = "search:#{domain}:alpha"

    position = ->(id : String) do
      JSON::Any.new({
        "score"    => JSON::Any.new(0.5),
        "domain"   => JSON::Any.new(domain),
        "doc_type" => JSON::Any.new(doctype),
        "id"       => JSON::Any.new(id),
      } of String => JSON::Any)
    end
    make_cursor = ->(version : Int32, count : Int32) do
      fields = {
        "restart" => position.call("restart"),
        "exclude" => JSON::Any.new(Array.new(count) { |i| position.call("progress-#{i}") }),
      } of String => JSON::Any
      Facet::Util::KeysetCursor.encode_payload(scope, fields, version)
    end

    old_cursor = make_cursor.call(1, 5)
    old_response = get_search("/Api/#{domain}/search?q=alpha&cursor=#{old_cursor}")
    assert_http_status(old_response, 422)

    six_cursor = make_cursor.call(2, 6)
    six_response = get_search("/Api/#{domain}/search?q=alpha&cursor=#{six_cursor}")
    assert_http_status(six_response, 422)

    five_cursor = make_cursor.call(2, 5)
    five_response = get_search("/Api/#{domain}/search?q=alpha&cursor=#{five_cursor}")
    assert_http_status(five_response, 200)
  end

  it "404s an unknown domain without disclosing it" do
    resp = get_search("/Api/no_such_#{unique_suffix}/search?q=anything")
    assert_http_status(resp, 404)
  end

  it "serves the app-wide route ungated by the domain check" do
    resp = query_search("/Api/search", %({"q": "zz_no_such_term_#{unique_suffix}"}))
    assert_http_status(resp, 200)
    body = parse_body(resp)
    body["meta"]["scope"].as_s.should eq("app")
    body["data"].as_a.size.should eq(0)
  end
end

# ── B-115 — template-less doctypes match the staged fallback corpus ──────

describe "Search endpoint — template-less doctypes", tags: "db" do
  it "matches a template-less doctype through its staged folded display_name (B-115)" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    bare = %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true,
              "display_name": "{{ name }}", "fields": {"name": {"type": "string"}}})
    create_doctype_expect_ok(bare)
    doc_id = create_search_doc(domain, doctype, "Findme Unique")

    # No `search` template: the write path stages the folded display_name
    # as the corpus (B-115), the same rows the bare `search` list filter
    # matches — the palette agrees with the list filter.
    resp = get_search("/Api/#{domain}/search?q=findme")
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["id"].as_s.should eq(doc_id)
    hits.first["display_name"].as_s.should eq("Findme Unique")
  end

  it "gives a child with no corpus and no label no match" do
    domain = "d#{unique_suffix}"
    root_dt = "R#{unique_suffix}"
    child_dt = "C#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_dt, %(, "children": {"items": {"doctype": "#{child_dt}", "collection": true}})))
    # A child may declare neither template (the B-296 label gate exempts
    # children): the corpus and the label both stay NULL, so the branch
    # matches nothing — the same rows the bare `search` list filter can
    # only reach by document id.
    bare_child = %({"doctype": "#{child_dt}", "domain": "#{domain}", "aggregate_root": false,
                    "member_of": "#{root_dt}", "fields": {"label": {"type": "string"}}})
    create_doctype_expect_ok(bare_child)

    root_id = create_search_doc(domain, root_dt, "Quiet Root")
    create_search_child(domain, child_dt, "Invisible Unique", root_id)

    resp = get_search("/Api/#{domain}/search?q=invisible")
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)
  end
end

# ── RBAC — grants and scope fragments ─────────────────────────────────────

describe "Search endpoint — RBAC branches", tags: "db" do
  it "gives a doctype without a read grant no branch" do
    domain = "d#{unique_suffix}"
    granted = "G#{unique_suffix}"
    denied = "D#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, granted))
    create_doctype_expect_ok(build_doctype(domain, denied))
    create_search_doc(domain, granted, "Grantzone Item")
    create_search_doc(domain, denied, "Grantzone Item")

    # The caller may read the granted doctype only; the denied one
    # contributes no branch and leaks nothing.
    perm = Facet::RBAC::Permission.new(action: "read", domain: domain, path: [granted])
    ctx = Facet::RBAC::AuthContext.authenticated(
      "acc_#{unique_suffix}",
      Facet::RBAC::ActiveRole.new(
        role_id: "search_reader",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [perm],
      ),
    )

    resp = call_api_as(get_search_request("/Api/#{domain}/search?q=grantzone"), ctx)
    assert_http_status(resp, 200)
    groups = parse_body(resp)["data"].as_a
    groups.size.should eq(1)
    groups.first["doctype"].as_s.should eq(granted)
  end

  it "filters rows through the doctype's scope fragments" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    account = "acc_#{unique_suffix}"
    mine_id = create_search_doc(domain, doctype, "Scoped Mine", owner_id: "iam.Account.#{account}")
    create_search_doc(domain, doctype, "Scoped Theirs", owner_id: "iam.Account.acc_other")

    perm = Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype], scope: ["$mine"])
    ctx = Facet::RBAC::AuthContext.authenticated(
      account,
      Facet::RBAC::ActiveRole.new(
        role_id: "search_scoped",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [perm],
      ),
    )

    resp = call_api_as(get_search_request("/Api/#{domain}/search?q=scoped"), ctx)
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["id"].as_s.should eq(mine_id)
  end

  it "fails closed when the scope fragments are unsatisfiable" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    create_search_doc(domain, doctype, "Closed Shop")

    # A scope alias the definition does not declare fails to expand —
    # the enforcer emits `1=0`, the branch matches nothing.
    perm = Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype], scope: ["$missing_scope"])
    ctx = Facet::RBAC::AuthContext.authenticated(
      "acc_#{unique_suffix}",
      Facet::RBAC::ActiveRole.new(
        role_id: "search_broken_scope",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [perm],
      ),
    )

    resp = call_api_as(get_search_request("/Api/#{domain}/search?q=closed"), ctx)
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)
  end
end

# ── Child → root combination ──────────────────────────────────────────────

describe "Search endpoint — child to root", tags: "db" do
  it "anchors a one-level child hit at its root" do
    domain = "d#{unique_suffix}"
    root_dt = "R#{unique_suffix}"
    child_dt = "C#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_dt, %(, "children": {"items": {"doctype": "#{child_dt}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, child_dt, root_dt))

    root_id = create_search_doc(domain, root_dt, "Root Bundle")
    child_id = create_search_child(domain, child_dt, "Inventory Entry", root_id)

    resp = get_search("/Api/#{domain}/search?q=inventory")
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hit = hits.first
    hit["id"].as_s.should eq(child_id)
    hit["display_name"].as_s.should eq("Inventory Entry")
    hit["child_label"].as_s.should eq("Inventory Entry")
    hit["root_doctype"].as_s.should eq(root_dt)
    hit["root_id"].as_s.should eq(root_id)
    hit["root_display_name"].as_s.should eq("Root Bundle")

    # The root itself is searchable and anchors to itself.
    resp = get_search("/Api/#{domain}/search?q=bundle")
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["id"].as_s.should eq(root_id)
    hits.first["child_label"].raw.should be_nil
    hits.first["root_id"].as_s.should eq(root_id)
  end

  it "walks a two-hop chain through a template-less intermediate" do
    domain = "d#{unique_suffix}"
    root_dt = "R#{unique_suffix}"
    mid_dt = "M#{unique_suffix}"
    leaf_dt = "L#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_dt, %(, "children": {"mids": {"doctype": "#{mid_dt}", "collection": true}})))
    # The intermediate carries no search template — its corpus is the
    # folded display_name (B-115), and it also joins the walk.
    create_doctype_expect_ok(build_child_doctype(domain, mid_dt, root_dt, with_search: false, extra: %(, "children": {"leaves": {"doctype": "#{leaf_dt}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, leaf_dt, mid_dt))

    root_id = create_search_doc(domain, root_dt, "Top Root")
    mid_id = create_search_child(domain, mid_dt, "Mid Node", root_id)
    leaf_id = create_search_child(domain, leaf_dt, "Deep Leaf", mid_id)

    resp = get_search("/Api/#{domain}/search?q=deep")
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["id"].as_s.should eq(leaf_id)
    hits.first["child_label"].as_s.should eq("Deep Leaf")
    hits.first["root_doctype"].as_s.should eq(root_dt)
    hits.first["root_id"].as_s.should eq(root_id)
    hits.first["root_display_name"].as_s.should eq("Top Root")
  end

  it "keeps same-named child doctypes of different domains apart" do
    # Two domains each declare a child doctype with the SAME name but a
    # different parent. The composition walk is domain-scoped: neither
    # domain's pm rows may steer (or strand) the other's climb.
    domain_a = "da#{unique_suffix}"
    domain_b = "db#{unique_suffix}"
    shared_child = "Sh#{unique_suffix}"
    root_a = "Ra#{unique_suffix}"
    root_b = "Rb#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain_a) }
    with_db { |db| ensure_domain(db, domain_b) }
    create_doctype_expect_ok(build_doctype(domain_a, root_a, %(, "children": {"items": {"doctype": "#{shared_child}", "collection": true}})))
    create_doctype_expect_ok(build_doctype(domain_b, root_b, %(, "children": {"items": {"doctype": "#{shared_child}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain_a, shared_child, root_a))
    create_doctype_expect_ok(build_child_doctype(domain_b, shared_child, root_b))

    root_a_id = create_search_doc(domain_a, root_a, "Alpha Bundle")
    root_b_id = create_search_doc(domain_b, root_b, "Beta Bundle")
    create_search_child(domain_a, shared_child, "Shared Entry", root_a_id)
    create_search_child(domain_b, shared_child, "Shared Entry", root_b_id)

    resp = get_search("/Api/#{domain_a}/search?q=shared")
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["root_doctype"].as_s.should eq(root_a)
    hits.first["root_id"].as_s.should eq(root_a_id)
  end

  it "drops a child hit whose root the caller cannot read" do
    domain = "d#{unique_suffix}"
    root_dt = "R#{unique_suffix}"
    child_dt = "C#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_dt, %(, "children": {"items": {"doctype": "#{child_dt}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, child_dt, root_dt))

    root_id = create_search_doc(domain, root_dt, "Locked Root")
    create_search_child(domain, child_dt, "Hidden Child", root_id)

    # Read grant on the child only — the root scope check denies, so the
    # hit never reaches the client.
    child_perm = Facet::RBAC::Permission.new(action: "read", domain: domain, path: [child_dt])
    ctx = Facet::RBAC::AuthContext.authenticated(
      "acc_#{unique_suffix}",
      Facet::RBAC::ActiveRole.new(
        role_id: "child_only",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [child_perm],
      ),
    )

    resp = call_api_as(get_search_request("/Api/#{domain}/search?q=hidden"), ctx)
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)

    # The same caller sees the child once the root grant is added.
    ctx = Facet::RBAC::AuthContext.authenticated(
      "acc_#{unique_suffix}",
      Facet::RBAC::ActiveRole.new(
        role_id: "child_and_root",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [
          child_perm,
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [root_dt]),
        ],
      ),
    )
    resp = call_api_as(get_search_request("/Api/#{domain}/search?q=hidden"), ctx)
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["root_id"].as_s.should eq(root_id)
  end

  it "drops a child hit whose root is deleted" do
    domain = "d#{unique_suffix}"
    root_dt = "R#{unique_suffix}"
    child_dt = "C#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_dt, %(, "children": {"items": {"doctype": "#{child_dt}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, child_dt, root_dt))

    root_id = create_search_doc(domain, root_dt, "Doomed Root")
    child_id = create_search_child(domain, child_dt, "Orphan Candidate", root_id)

    # A low-level delete skips the service's cascade, so the child stays
    # live while the root is a tombstone — the walk must refuse to
    # anchor on it.
    with_db do |db|
      Facet::Mutation::Client.delete(db, domain, root_dt, root_id)
    end

    resp = get_search("/Api/#{domain}/search?q=orphan")
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)

    # Sanity: the child row is still live, so the empty result came from
    # the root scope check, not from a cascade.
    with_db do |db|
      live = db.query_one?(
        "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
        domain, child_dt, child_id, as: Int32)
      live.should eq(1)
    end
  end

  it "drops a child hit whose parent chain is broken" do
    domain = "d#{unique_suffix}"
    root_dt = "R#{unique_suffix}"
    child_dt = "C#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_dt, %(, "children": {"items": {"doctype": "#{child_dt}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, child_dt, root_dt))

    root_id = create_search_doc(domain, root_dt, "Valid Root")
    child_id = create_search_child(domain, child_dt, "Broken Chain", root_id)
    with_db do |db|
      db.exec(
        "UPDATE projections SET meta = jsonb_set(meta, '{parent_id}', '\"missing_parent_id\"'::jsonb) WHERE id = $1",
        child_id,
      )
    end

    resp = get_search("/Api/#{domain}/search?q=broken")
    assert_http_status(resp, 200)
    parse_body(resp)["data"].as_a.size.should eq(0)
  end

  it "keeps same numeric child ids in different doctypes apart" do
    domain = "d#{unique_suffix}"
    root_a = "Ra#{unique_suffix}"
    root_b = "Rb#{unique_suffix}"
    child_a = "Ca#{unique_suffix}"
    child_b = "Cb#{unique_suffix}"
    id_extra = %(, "identifier": {"template": "####"})
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, root_a, %(, "children": {"items": {"doctype": "#{child_a}", "collection": true}})))
    create_doctype_expect_ok(build_doctype(domain, root_b, %(, "children": {"items": {"doctype": "#{child_b}", "collection": true}})))
    # Two child doctypes each start their own sequence at 0001, so their
    # first documents share an id string with different roots.
    create_doctype_expect_ok(build_child_doctype(domain, child_a, root_a, extra: id_extra))
    create_doctype_expect_ok(build_child_doctype(domain, child_b, root_b, extra: id_extra))

    root_a_id = create_search_doc(domain, root_a, "Root Alpha")
    root_b_id = create_search_doc(domain, root_b, "Root Beta")
    child_a_id = create_search_child(domain, child_a, "Twin Collision", root_a_id)
    child_b_id = create_search_child(domain, child_b, "Twin Collision", root_b_id)
    child_a_id.should eq("0001")
    child_b_id.should eq("0001")

    resp = get_search("/Api/#{domain}/search?q=twin%20collision")
    assert_http_status(resp, 200)
    by_doctype = {} of String => JSON::Any
    parse_body(resp)["data"].as_a.each do |group|
      by_doctype[group["doctype"].as_s] = group["hits"].as_a.first
    end
    by_doctype[child_a]["id"].as_s.should eq(child_a_id)
    by_doctype[child_a]["root_id"].as_s.should eq(root_a_id)
    by_doctype[child_b]["id"].as_s.should eq(child_b_id)
    by_doctype[child_b]["root_id"].as_s.should eq(root_b_id)
  end

  it "applies the root read check per doctype when child ids collide" do
    domain = "d#{unique_suffix}"
    locked_root = "Lr#{unique_suffix}"
    open_root = "Or#{unique_suffix}"
    locked_child = "Lc#{unique_suffix}"
    open_child = "Oc#{unique_suffix}"
    id_extra = %(, "identifier": {"template": "####"})
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, locked_root, %(, "children": {"items": {"doctype": "#{locked_child}", "collection": true}})))
    create_doctype_expect_ok(build_doctype(domain, open_root, %(, "children": {"items": {"doctype": "#{open_child}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, locked_child, locked_root, extra: id_extra))
    create_doctype_expect_ok(build_child_doctype(domain, open_child, open_root, extra: id_extra))

    locked_root_id = create_search_doc(domain, locked_root, "Locked Anchor")
    open_root_id = create_search_doc(domain, open_root, "Open Anchor")
    locked_child_id = create_search_child(domain, locked_child, "Guarded Twin", locked_root_id)
    open_child_id = create_search_child(domain, open_child, "Guarded Twin", open_root_id)
    locked_child_id.should eq("0001")
    open_child_id.should eq("0001")

    ctx = Facet::RBAC::AuthContext.authenticated(
      "acc_#{unique_suffix}",
      Facet::RBAC::ActiveRole.new(
        role_id: "colliding_children",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [locked_child]),
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [open_child]),
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [open_root]),
        ],
      ),
    )
    resp = call_api_as(get_search_request("/Api/#{domain}/search?q=guarded%20twin"), ctx)
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(1)
    hits.first["id"].as_s.should eq(open_child_id)
    hits.first["root_id"].as_s.should eq(open_root_id)
  end

  it "keeps same numeric child ids in different domains apart" do
    domain_a = "da#{unique_suffix}"
    domain_b = "db#{unique_suffix}"
    root_a = "Ra#{unique_suffix}"
    root_b = "Rb#{unique_suffix}"
    child_a = "Ca#{unique_suffix}"
    child_b = "Cb#{unique_suffix}"
    id_extra = %(, "identifier": {"template": "####"})
    with_db { |db| ensure_domain(db, domain_a) }
    with_db { |db| ensure_domain(db, domain_b) }
    create_doctype_expect_ok(build_doctype(domain_a, root_a, %(, "children": {"items": {"doctype": "#{child_a}", "collection": true}})))
    create_doctype_expect_ok(build_doctype(domain_b, root_b, %(, "children": {"items": {"doctype": "#{child_b}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain_a, child_a, root_a, extra: id_extra))
    create_doctype_expect_ok(build_child_doctype(domain_b, child_b, root_b, extra: id_extra))

    root_a_id = create_search_doc(domain_a, root_a, "Domain A Root")
    root_b_id = create_search_doc(domain_b, root_b, "Domain B Root")
    child_a_id = create_search_child(domain_a, child_a, "Twin Domicile", root_a_id)
    child_b_id = create_search_child(domain_b, child_b, "Twin Domicile", root_b_id)
    child_a_id.should eq("0001")
    child_b_id.should eq("0001")

    resp = get_search("/Api/search?q=twin%20domicile")
    assert_http_status(resp, 200)
    by_domain = {} of String => JSON::Any
    parse_body(resp)["data"].as_a.each do |group|
      by_domain[group["domain"].as_s] = group["hits"].as_a.first
    end
    by_domain[domain_a]["id"].as_s.should eq(child_a_id)
    by_domain[domain_a]["root_id"].as_s.should eq(root_a_id)
    by_domain[domain_b]["id"].as_s.should eq(child_b_id)
    by_domain[domain_b]["root_id"].as_s.should eq(root_b_id)
  end
end

# ── Caps and rank order ───────────────────────────────────────────────────

describe "Search endpoint — doctype batch boundaries", tags: "db" do
  after_each do
    Facet::Search::Query.doctype_batch_size = Facet::RBAC::ReadEnforcer::DOCTYPE_BATCH_SIZE
  end

  it "keeps rank and the overall cap across one-doctype statements" do
    domain = "d#{unique_suffix}"
    term = "batch#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    expected_ids = Array.new(30) do |i|
      doctype = "B#{i}#{unique_suffix}"
      create_doctype_expect_ok(build_doctype(domain, doctype))
      create_search_doc(domain, doctype, "#{term} #{i}")
    end

    Facet::Search::Query.doctype_batch_size = 1
    domain_response = get_search("/Api/#{domain}/search?q=#{term}")
    assert_http_status(domain_response, 200)
    domain_body = parse_body(domain_response)
    domain_body["meta"]["count"].raw.should eq(Facet::Search::OVERALL_CAP)
    domain_hits = domain_body["data"].as_a.flat_map(&.["hits"].as_a)
    domain_hits.size.should eq(Facet::Search::OVERALL_CAP)
    domain_ids = domain_hits.map(&.["id"].as_s)
    domain_ids.uniq!.size.should eq(Facet::Search::OVERALL_CAP)
    ranks = domain_hits.map(&.["rank"].as_f)
    ranks.should eq(ranks.dup.sort! { |a, b| b <=> a })
    domain_hits.each { |hit| expected_ids.should contain(hit["id"].as_s) }
    domain_cursor = domain_body["meta"]["next_cursor"].as_s
    domain_second = get_search("/Api/#{domain}/search?q=#{term}&cursor=#{domain_cursor}")
    assert_http_status(domain_second, 200)
    domain_second_body = parse_body(domain_second)
    domain_second_ids = search_page_hits(domain_second_body).map(&.["id"].as_s)
    domain_second_ids.size.should eq(5)
    domain_second_body["meta"]["next_cursor"].raw.should be_nil
    (domain_ids + domain_second_ids).uniq!.size.should eq(30)

    app_response = get_search("/Api/search?q=#{term}")
    assert_http_status(app_response, 200)
    app_body = parse_body(app_response)
    app_hits = search_page_hits(app_body)
    app_ids = app_hits.map(&.["id"].as_s)
    app_ids.sort!.should eq(domain_ids.sort!)
    app_cursor = app_body["meta"]["next_cursor"].as_s
    app_second = get_search("/Api/search?q=#{term}&cursor=#{app_cursor}")
    assert_http_status(app_second, 200)
    app_second_body = parse_body(app_second)
    app_second_ids = search_page_hits(app_second_body).map(&.["id"].as_s)
    app_second_ids.sort!.should eq(domain_second_ids.sort!)
    app_second_body["meta"]["next_cursor"].raw.should be_nil
    (app_ids + app_second_ids).uniq!.size.should eq(30)
  end
end

describe "Search endpoint — caps and rank order", tags: "db" do
  it "pages six hits in one doctype five at a time" do
    domain = "d#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype))
    expected_ids = Array.new(6) { create_search_doc(domain, doctype, "Overflow Item") }.sort

    actual = [] of String
    sizes = [] of Int32
    cursor : String? = nil
    pages = 0
    loop do
      path = "/Api/#{domain}/search?q=overflow"
      path += "&cursor=#{cursor}" if cursor
      resp = get_search(path)
      assert_http_status(resp, 200)
      body = parse_body(resp)
      hits = search_page_hits(body)
      sizes << hits.size
      actual.concat(hits.map(&.["id"].as_s))
      cursor = body["meta"]["next_cursor"].as_s?
      pages += 1
      break if cursor.nil?
      raise "search cursor did not terminate" if pages > 3
    end

    sizes.should eq([5, 1])
    actual.should eq(expected_ids)
    actual.uniq!.size.should eq(6)
  end

  it "continues 26 overall hits through GET and QUERY without duplicates" do
    domain = "d#{unique_suffix}"
    suffix = unique_suffix
    with_db { |db| ensure_domain(db, domain) }
    expected_ids = [] of String
    {5, 5, 5, 5, 5, 1}.each_with_index do |count, i|
      doctype = "N#{i}#{suffix}"
      create_doctype_expect_ok(build_doctype(domain, doctype))
      count.times do
        expected_ids << create_search_doc(domain, doctype, "Capped Sea")
      end
    end

    first = get_search("/Api/#{domain}/search?q=capped%20sea")
    assert_http_status(first, 200)
    first_body = parse_body(first)
    first_hits = search_page_hits(first_body)
    first_hits.size.should eq(Facet::Search::OVERALL_CAP)
    cursor = first_body["meta"]["next_cursor"].as_s

    second = query_search("/Api/#{domain}/search", %({"q": "capped sea", "cursor": #{cursor.to_json}}))
    assert_http_status(second, 200)
    second_body = parse_body(second)
    second_hits = search_page_hits(second_body)
    second_hits.size.should eq(1)
    second_body["meta"]["next_cursor"].raw.should be_nil

    actual = first_hits + second_hits
    actual.map(&.["id"].as_s).sort!.should eq(expected_ids.sort!)
    actual.map(&.["id"].as_s).uniq!.size.should eq(26)
  end

  it "keeps equal-score rows skipped by per-doctype caps" do
    domain = "d#{unique_suffix}"
    suffix = unique_suffix
    with_db { |db| ensure_domain(db, domain) }
    expected_ids = [] of String
    6.times do |i|
      doctype = "T#{i}#{suffix}"
      create_doctype_expect_ok(build_doctype(domain, doctype))
      6.times do
        expected_ids << create_search_doc(domain, doctype, "Equal Score")
      end
    end

    actual = [] of String
    sizes = [] of Int32
    cursor : String? = nil
    pages = 0
    loop do
      path = "/Api/#{domain}/search?q=equal%20score"
      path += "&cursor=#{cursor}" if cursor
      resp = get_search(path)
      assert_http_status(resp, 200)
      body = parse_body(resp)
      hits = search_page_hits(body)
      sizes << hits.size
      actual.concat(hits.map(&.["id"].as_s))
      cursor = body["meta"]["next_cursor"].as_s?
      pages += 1
      break if cursor.nil?
      raise "equal-score cursor did not terminate" if pages > 4
    end

    sizes.should eq([25, 10, 1])
    actual.size.should eq(36)
    actual.uniq!.size.should eq(36)
    actual.sort!.should eq(expected_ids.sort!)
  end

  it "keeps prior cap exclusions across three pages with a bounded cursor" do
    domain = "d#{unique_suffix}"
    suffix = unique_suffix
    doctype_a = "A#{suffix}"
    doctype_b = "B#{suffix}"
    term = "cursor#{suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, doctype_a))
    create_doctype_expect_ok(build_doctype(domain, doctype_b))
    a_ids = Array.new(11) { create_search_doc(domain, doctype_a, term) }.sort!
    b_id = create_search_doc(domain, doctype_b, term)

    pages = [] of Array(String)
    cursor : String? = nil
    3.times do
      path = "/Api/#{domain}/search?q=#{term}"
      path += "&cursor=#{cursor}" if cursor
      resp = get_search(path)
      assert_http_status(resp, 200)
      body = parse_body(resp)
      pages << search_page_hits(body).map(&.["id"].as_s)
      cursor = body["meta"]["next_cursor"].as_s?
      if cursor
        payload = Facet::Util::KeysetCursor.decode_payload(
          cursor, "search:#{domain}:#{term}", ["restart", "exclude"], 2)
        payload["v"].as_i64.should eq(2)
        payload["exclude"].as_a.size.should be <= Facet::Search::CURSOR_PROGRESS_CAP
        cursor.bytesize.should be <= 16_384
      end
    end

    cursor.should be_nil
    pages.should eq([
      a_ids.first(5) + [b_id],
      a_ids[5, 5],
      [a_ids.last],
    ])
    actual = pages.flat_map { |page| page }
    actual.uniq.size.should eq(12)
    actual.sort!.should eq((a_ids + [b_id]).sort!)
  end

  it "bounds progress across overall-cap pages without losing equal-score rows" do
    domain = "d#{unique_suffix}"
    suffix = unique_suffix
    term = "progress#{suffix}"
    with_db { |db| ensure_domain(db, domain) }
    expected_ids = [] of String
    6.times do |i|
      doctype = "T#{i}#{suffix}"
      create_doctype_expect_ok(build_doctype(domain, doctype))
      11.times { expected_ids << create_search_doc(domain, doctype, term) }
    end

    actual = [] of String
    sizes = [] of Int32
    cursor : String? = nil
    pages = 0
    loop do
      path = "/Api/#{domain}/search?q=#{term}"
      path += "&cursor=#{cursor}" if cursor
      resp = get_search(path)
      assert_http_status(resp, 200)
      body = parse_body(resp)
      hits = search_page_hits(body)
      sizes << hits.size
      actual.concat(hits.map(&.["id"].as_s))
      cursor = body["meta"]["next_cursor"].as_s?
      if cursor
        payload = Facet::Util::KeysetCursor.decode_payload(
          cursor, "search:#{domain}:#{term}", ["restart", "exclude"], 2)
        payload["v"].as_i64.should eq(2)
        payload["exclude"].as_a.size.should be <= Facet::Search::CURSOR_PROGRESS_CAP
        cursor.bytesize.should be <= 16_384
      end
      pages += 1
      break if cursor.nil?
      raise "bounded search cursor did not terminate" if pages > 10
    end

    sizes.size.should be >= 3
    sizes.first.should eq(Facet::Search::OVERALL_CAP)
    actual.size.should eq(expected_ids.size)
    actual.uniq.size.should eq(expected_ids.size)
    actual.sort!.should eq(expected_ids.sort!)
  end

  it "emits no cursor at exact per-doctype and overall caps" do
    domain = "d#{unique_suffix}"
    suffix = unique_suffix
    with_db { |db| ensure_domain(db, domain) }
    5.times do |i|
      doctype = "E#{i}#{suffix}"
      create_doctype_expect_ok(build_doctype(domain, doctype))
      5.times { create_search_doc(domain, doctype, "Exact Cap") }
    end

    resp = get_search("/Api/#{domain}/search?q=exact%20cap")
    assert_http_status(resp, 200)
    body = parse_body(resp)
    search_page_hits(body).size.should eq(25)
    body["data"].as_a.size.should eq(5)
    body["meta"]["next_cursor"].raw.should be_nil
  end

  it "does not let denied roots consume page or cursor positions" do
    domain = "d#{unique_suffix}"
    suffix = unique_suffix
    locked_root = "Lr#{suffix}"
    open_root = "Or#{suffix}"
    locked_child = "Lc#{suffix}"
    open_child = "Oc#{suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, locked_root, %(, "children": {"items": {"doctype": "#{locked_child}", "collection": true}})))
    create_doctype_expect_ok(build_doctype(domain, open_root, %(, "children": {"items": {"doctype": "#{open_child}", "collection": true}})))
    create_doctype_expect_ok(build_child_doctype(domain, locked_child, locked_root))
    create_doctype_expect_ok(build_child_doctype(domain, open_child, open_root))

    locked_root_id = create_search_doc(domain, locked_root, "Locked Anchor")
    open_root_id = create_search_doc(domain, open_root, "Open Anchor")
    locked_ids = Array.new(6) { |i| create_search_child(domain, locked_child, "Guarded Page #{i}", locked_root_id) }
    open_ids = Array.new(6) { |i| create_search_child(domain, open_child, "Guarded Page #{i}", open_root_id) }
    ctx = Facet::RBAC::AuthContext.authenticated(
      "acc_#{unique_suffix}",
      Facet::RBAC::ActiveRole.new(
        role_id: "paged_roots",
        visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
        permissions: [
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [locked_child]),
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [open_child]),
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [open_root]),
        ],
      ),
    )

    actual = [] of JSON::Any
    sizes = [] of Int32
    cursor : String? = nil
    pages = 0
    loop do
      path = "/Api/#{domain}/search?q=guarded%20page"
      path += "&cursor=#{cursor}" if cursor
      resp = call_api_as(get_search_request(path), ctx)
      assert_http_status(resp, 200)
      body = parse_body(resp)
      hits = search_page_hits(body)
      sizes << hits.size
      actual.concat(hits)
      cursor = body["meta"]["next_cursor"].as_s?
      pages += 1
      break if cursor.nil?
      raise "root-filtered cursor did not terminate" if pages > 3
    end

    sizes.should eq([5, 1])
    actual.map(&.["id"].as_s).sort!.should eq(open_ids.sort!)
    actual.map(&.["root_id"].as_s).uniq!.should eq([open_root_id])
    (actual.map(&.["id"].as_s) & locked_ids).should be_empty
  end

  it "ranks the exact label first" do
    domain = "d#{unique_suffix}"
    exact_dt = "E#{unique_suffix}"
    long_dt = "W#{unique_suffix}"
    with_db { |db| ensure_domain(db, domain) }
    create_doctype_expect_ok(build_doctype(domain, exact_dt))
    create_doctype_expect_ok(build_doctype(domain, long_dt))
    exact_id = create_search_doc(domain, exact_dt, "Ranked Zed")
    create_search_doc(domain, long_dt, "Ranked Zed plus a long tail of words")

    resp = get_search("/Api/#{domain}/search?q=ranked%20zed")
    assert_http_status(resp, 200)
    hits = parse_body(resp)["data"].as_a.flat_map(&.["hits"].as_a)
    hits.size.should eq(2)
    hits.first["id"].as_s.should eq(exact_id)
    ranks = hits.map(&.["rank"].as_f)
    ranks.should eq(ranks.sort { |a, b| b <=> a })
  end
end
