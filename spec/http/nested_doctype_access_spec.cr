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
describe "nested core.Domain -> core.DocType access" do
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
end
