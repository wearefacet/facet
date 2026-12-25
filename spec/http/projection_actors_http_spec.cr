# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Projection actor columns on the REST surface.
#
# `projections.created_by` / `last_updated_by` mirror the mutation log's
# `actioner_id`. The response builder (`Responders.document_meta`) emits them
# in `meta`, and the list grammar filters them through the dedicated actor
# WHERE branch. A system write stores `system`; the frontend maps it to the
# system label. `NULL` never appears for a live write.

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

private def actor_seed_doctype(db) : String
  ensure_domain(db, "actors")
  doctype = "Task#{unique_suffix(6)}"
  defn = %({
    "doctype": "#{doctype}",
    "domain": "actors",
    "schema_version": 1,
    "aggregate_root": true, "search": "{{ display_name }}",
    "fields": {"name": {"type": "string"}}
  })
  result = Facet::Document::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
  doctype
end

describe "projection actor columns on REST responses", tags: "db" do
  it "surfaces created_by and last_updated_by in the read meta" do
    with_db do |db|
      doctype = actor_seed_doctype(db)
      doc_id = create_doc_id_http("actors", doctype, %({"name": "row"}))

      resp = call_api(HTTP::Request.new("GET", "/Api/actors/#{doctype}/#{doc_id}"))
      assert_http_status(resp, 200)
      meta = JSON.parse(resp.body)["meta"].as_h
      # A system-principal write stamps `system` (the machine principal the
      # read path maps to the system label), never a human id.
      meta["created_by"]?.try(&.as_s).should eq("system")
      meta["last_updated_by"]?.try(&.as_s).should eq("system")
    end
  end

  it "surfaces the actors in the list meta and filters by created_by" do
    with_db do |db|
      doctype = actor_seed_doctype(db)
      doc_id = create_doc_id_http("actors", doctype, %({"name": "filtered"}))

      resp = call_api(HTTP::Request.new("GET", "/Api/actors/#{doctype}?filters[created_by__eq]=system"))
      assert_http_status(resp, 200)
      rows = JSON.parse(resp.body)["data"].as_a
      hit = rows.find! { |r| r["meta"]["id"].as_s == doc_id }
      hit["meta"]["created_by"]?.try(&.as_s).should eq("system")

      # A value that matches no actor returns the empty set.
      none = call_api(HTTP::Request.new("GET", "/Api/actors/#{doctype}?filters[created_by__eq]=nobody"))
      assert_http_status(none, 200)
      JSON.parse(none.body)["data"].as_a.should be_empty
    end
  end

  it "rejects an ordering operator on an actor column" do
    with_db do |db|
      doctype = actor_seed_doctype(db)
      create_doc_id_http("actors", doctype, %({"name": "x"}))

      resp = call_api(HTTP::Request.new("GET", "/Api/actors/#{doctype}?filters[created_by__gt]=system"))
      assert_http_status(resp, 422)
    end
  end
end
