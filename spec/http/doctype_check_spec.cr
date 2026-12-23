# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

describe "GET /Api/core/DocType/:id/check", tags: "db" do
  before_each do
    with_db do |db|
      ensure_domain(db, "orders")
    end
  end

  it "reports check issues, notices, reference errors and 404s across doctype definitions" do
    # returns 200 with an empty issues list for a doctype with no broken references
    with_db do |db|
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Widget",
        "domain": "orders",
        "schema_version": 1,
        "aggregate_root": true,
        "fields": {"name": {"type": "string", "required": true}},
        "search": "{{ name }}",
        "display_name": "{{ name }}"
      }))
      Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
      # Ship the standard views so the doctype stays clean — a missing
      # standard kind surfaces as a `:view` warning. One valid collection
      # view too — a viewless doctype surfaces a `:view` `:info` notice
      # (asserted in the example below).
      %w[view form quickView inline card].each do |kind|
        Facet::Mutation::Client.create(
          db, "core", "DocumentView",
          doc_id: "orders.Widget.document_view.#{kind}",
          content: %({"parent_doctype": "orders.Widget", "kind": "#{kind}"}),
          meta: %({"parent_id": "orders.Widget"}),
          actioner_id: "system:test",
        )
      end
      Facet::Mutation::Client.create(
        db, "core", "CollectionView",
        doc_id: "orders.Widget.collection_view.all",
        content: %({"name": "All", "surface": "table", "config": {"columns": [{"key": "name"}]}}),
        meta: %({"parent_id": "orders.Widget"}),
        actioner_id: "system:test",
      )
    end

    resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/orders.Widget/check"))
    assert_http_status(resp, 200)
    body = JSON.parse(resp.body)
    body["data"]["doctype_id"].as_s.should eq("orders.Widget")
    body["data"]["issues"].as_a.should be_empty

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      ensure_domain(db, "orders")
    end

    # returns a :view :info notice when the doctype has no collection views
    with_db do |db|
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Viewless",
        "domain": "orders",
        "schema_version": 1,
        "aggregate_root": true,
        "fields": {"name": {"type": "string", "required": true}},
        "search": "{{ name }}",
        "display_name": "{{ name }}"
      }))
      Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
    end

    resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/orders.Viewless/check"))
    assert_http_status(resp, 200)
    body = JSON.parse(resp.body)
    issues = body["data"]["issues"].as_a
    # The doctype also misses the five standard DocumentView kinds (each an
    # `:info` notice) — pick the zero-collection-views notice by message.
    notices = issues.select { |i| i["message"].as_s.includes?("No CollectionView defined") }
    notices.size.should eq(1)
    notices.first["severity"].as_s.should eq("info")
    notices.first["category"].as_s.should eq("view")
    notices.first["message"].as_s.should contain("orders.Viewless")

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      ensure_domain(db, "orders")
    end

    # returns 200 with :defaults findings when search and display_name are not declared
    # Written straight to the projection: the authoring gate refuses this
    # shape (B-296), and the check must still describe it for definitions
    # created before the gate existed.
    with_db do |db|
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Bare",
        "domain": "orders",
        "schema_version": 1,
        "aggregate_root": true,
        "fields": {"name": {"type": "string", "required": true}}
      }))
      Facet::Mutation::Client.create(
        db, "core", "DocType",
        doc_id: "orders.Bare",
        content: defn.to_json,
        actioner_id: "system:test",
      )
      Facet::Doctype::DefinitionStore.invalidate("orders.Bare")
    end

    resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/orders.Bare/check"))
    assert_http_status(resp, 200)
    body = JSON.parse(resp.body)
    issues = body["data"]["issues"].as_a
    defaults = issues.select { |i| i["category"].as_s == "defaults" }
    # Both templates absent (B-296): the aggregate root is an :error — the
    # authoring gate refuses to create it — plus the display_name :info.
    defaults.size.should eq(2)
    errors = defaults.select { |i| i["severity"].as_s == "error" }
    errors.size.should eq(1)
    errors[0]["message"].as_s.should contain("No display_name and no search template")
    infos = defaults.select { |i| i["severity"].as_s == "info" }
    infos.size.should eq(1)

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      ensure_domain(db, "orders")
    end

    # returns 200 with reference issues when the target doctype is not registered
    with_db do |db|
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Order",
        "domain": "orders",
        "schema_version": 1,
        "search": "{{ name }}",
        "fields": {
          "name": {"type": "string", "required": true},
          "customer": {"type": "reference", "doctype": "identity.Person"}
        }
      }))
      Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
    end

    resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/orders.Order/check"))
    assert_http_status(resp, 200)
    body = JSON.parse(resp.body)
    issues = body["data"]["issues"].as_a
    ref_issues = issues.select { |i| i["category"].as_s == "reference" }
    ref_issues.size.should eq(1)
    ref_issues[0]["field"].as_s.should eq("customer")
    ref_issues[0]["message"].as_s.should contain("identity.Person")

    # returns 404 for an unknown doctype
    resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/orders.Nonexistent/check"))
    assert_http_status(resp, 404)
    body = JSON.parse(resp.body)
    body["error"].as_s.should contain("not found")

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      ensure_domain(db, "orders")
    end

    # includes the field key only when a field is associated with the issue
    with_db do |db|
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "Order",
        "domain": "orders",
        "schema_version": 1,
        "search": "{{ display_name }}",
        "fields": {
          "customer": {"type": "reference", "doctype": "identity.Person"}
        }
      }))
      Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
    end

    resp = call_api(HTTP::Request.new("GET", "/Api/core/DocType/orders.Order/check"))
    assert_http_status(resp, 200)
    body = JSON.parse(resp.body)
    issues = body["data"]["issues"].as_a
    # Reference issue on `customer` should include "field": "customer".
    issues.any? { |i| i["field"]?.try(&.as_s) == "customer" }.should be_true
  end
end
