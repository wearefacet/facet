# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

# Nested `core.Domain -> core.DocType` and view URLs must prove the stored
# Domain link under the shared Domain-first lock order.
describe "nested core.Domain -> core.DocType access", tags: "db" do
  it "patches and deletes a DocType and its view under the URL Domain parent" do
    with_db do |db|
      restore_seeded_baseline(db)
      ensure_domain(db, "nestedaccess")
      resp = create_doctype_http(%({
        "doctype": "NestedWidget", "domain": "nestedaccess", "schema_version": 1,
        "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {"name": {"type": "string"}}
      }))
      assert_http_status(resp, 201)
      doctype_id = JSON.parse(resp.body)["meta"]["id"].as_s

      patch = HTTP::Request.new(
        "PATCH", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"description": "from nested"}),
      )
      assert_http_status(call_api(patch), 200)
      stored = db.query_one(
        "SELECT content->>'description' FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
        doctype_id, as: String)
      stored.should eq("from nested")

      wrong_parent = HTTP::Request.new(
        "PATCH", "/Api/core/Domain/other/doctypes/#{doctype_id}",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"description": "wrong parent"}),
      )
      assert_http_status(call_api(wrong_parent), 404)

      view_resp = call_api(HTTP::Request.new(
        "POST", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"name": "Nested view", "surface": "table"}),
      ))
      assert_http_status(view_resp, 201)
      view_id = JSON.parse(view_resp.body)["meta"]["id"].as_s

      view_patch = HTTP::Request.new(
        "PATCH",
        "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view/#{view_id}",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"name": "Renamed view"}),
      )
      assert_http_status(call_api(view_patch), 200)

      wrong_view_parent = HTTP::Request.new(
        "PATCH",
        "/Api/core/Domain/other/doctypes/#{doctype_id}/collection_view/#{view_id}",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"name": "Wrong parent"}),
      )
      assert_http_status(call_api(wrong_view_parent), 404)

      view_delete = call_api(HTTP::Request.new(
        "DELETE",
        "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view/#{view_id}",
      ))
      assert_http_status(view_delete, 204)

      definition_delete = call_api(HTTP::Request.new(
        "DELETE", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}",
      ))
      assert_http_status(definition_delete, 204)
    end
  end

  it "serves view read and list through the Domain URL for a doctype reader" do
    with_db do |db|
      restore_seeded_baseline(db)
      ensure_domain(db, "nestedaccess")
      resp = create_doctype_http(%({
        "doctype": "NestedWidget", "domain": "nestedaccess", "schema_version": 1,
        "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {"name": {"type": "string"}}
      }))
      assert_http_status(resp, 201)
      doctype_id = JSON.parse(resp.body)["meta"]["id"].as_s

      view_resp = call_api(HTTP::Request.new(
        "POST", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"name": "Reader view", "surface": "table"}),
      ))
      assert_http_status(view_resp, 201)
      view_id = JSON.parse(view_resp.body)["meta"]["id"].as_s

      role = rbac_role([rbac_perm("read", "nestedaccess.NestedWidget")])
      ctx = Facet::RBAC::AuthContext.authenticated("acc_view_reader", role)

      direct_list = call_api_as(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view"), ctx)
      assert_http_status(direct_list, 200)
      domain_list = call_api_as(HTTP::Request.new("GET", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view"), ctx)
      assert_http_status(domain_list, 200)
      JSON.parse(domain_list.body)["data"].as_a.map(&.["meta"]["id"].as_s).should eq(
        JSON.parse(direct_list.body)["data"].as_a.map(&.["meta"]["id"].as_s)
      )

      direct_read = call_api_as(HTTP::Request.new("GET", "/Api/core/DocType/#{doctype_id}/collection_view/#{view_id}"), ctx)
      assert_http_status(direct_read, 200)
      domain_read = call_api_as(HTTP::Request.new("GET", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view/#{view_id}"), ctx)
      assert_http_status(domain_read, 200)
    end
  end

  it "answers 403 before checking the Domain-DocType link for a denied caller" do
    with_db do |db|
      restore_seeded_baseline(db)
      ensure_domain(db, "nestedaccess")
      ensure_domain(db, "nestedother")
      resp = create_doctype_http(%({
        "doctype": "NestedWidget", "domain": "nestedaccess", "schema_version": 1,
        "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {"name": {"type": "string"}}
      }))
      assert_http_status(resp, 201)
      doctype_id = JSON.parse(resp.body)["meta"]["id"].as_s

      role = rbac_role([rbac_perm("approve", "nestedaccess.NestedWidget")])
      ctx = Facet::RBAC::AuthContext.authenticated("acc_denied_metadata", role)
      [
        "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view",
        "/Api/core/Domain/nestedaccess/doctypes/missing_dt/collection_view",
        "/Api/core/Domain/nestedother/doctypes/#{doctype_id}/collection_view",
      ].each do |path|
        assert_http_status(call_api_as(HTTP::Request.new("GET", path), ctx), 403)
      end
    end
  end

  it "rejects a view read or list under the wrong Domain URL" do
    with_db do |db|
      restore_seeded_baseline(db)
      ensure_domain(db, "nestedaccess")
      ensure_domain(db, "nestedother")
      resp = create_doctype_http(%({
        "doctype": "NestedWidget", "domain": "nestedaccess", "schema_version": 1,
        "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {"name": {"type": "string"}}
      }))
      assert_http_status(resp, 201)
      doctype_id = JSON.parse(resp.body)["meta"]["id"].as_s

      view_resp = call_api(HTTP::Request.new(
        "POST", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view",
        headers: HTTP::Headers{"Content-Type" => "application/json"},
        body: %({"name": "Reader view", "surface": "table"}),
      ))
      assert_http_status(view_resp, 201)
      view_id = JSON.parse(view_resp.body)["meta"]["id"].as_s

      role = rbac_role([rbac_perm("read", "nestedaccess.NestedWidget")])
      ctx = Facet::RBAC::AuthContext.authenticated("acc_view_reader", role)

      domain_list = call_api_as(
        HTTP::Request.new("GET", "/Api/core/Domain/nestedaccess/doctypes/#{doctype_id}/collection_view"), ctx)
      assert_http_status(domain_list, 200)
      etag = domain_list.headers["ETag"]?
      etag.should_not be_nil

      wrong_list = HTTP::Request.new(
        "GET", "/Api/core/Domain/nestedother/doctypes/#{doctype_id}/collection_view",
        HTTP::Headers{"If-None-Match" => etag.not_nil!},
      )
      assert_http_status(call_api_as(wrong_list, ctx), 404)

      wrong_read = HTTP::Request.new(
        "GET", "/Api/core/Domain/nestedother/doctypes/#{doctype_id}/collection_view/#{view_id}")
      assert_http_status(call_api_as(wrong_read, ctx), 404)

      # The single-segment child collection under the Domain still works.
      collections = call_api_as(HTTP::Request.new("GET", "/Api/core/Domain/nestedaccess/doctypes"), nil)
      assert_http_status(collections, 200)
    end
  end
end
