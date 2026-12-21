# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../support/doctype_helper"

# Regression specs for the sidecar route-owned writes separation (F02).
# The nested sidecar route owns its `target` column only. Every other
# caller-supplied read-only or replicated field stays refused on create.

private def seed_sidecar_route_writes_fixture(db : DB::Connection, domain : String) : {String, String, String}
  ensure_domain(db, domain)
  ensure_domain(db, "core")

  sidecar_doctype = "Sidecar#{unique_suffix}"
  sidecar_defn = %({
    "doctype": "#{sidecar_doctype}",
    "domain": "core",
    "sidecar": true,
    "surface": "note",
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": {
      "target": { "type": "reference", "required": true, "read_only": true, "dangling": true },
      "body": { "type": "longtext", "required": true },
      "locked_note": { "type": "string", "read_only": true }
    }
  })
  Facet::Doctype::DefinitionStore.cache.clear
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", sidecar_defn, Facet::RBAC::AuthContext.system))

  host_doctype = "Host#{unique_suffix}"
  host_defn = %({
    "doctype": "#{host_doctype}",
    "domain": "#{domain}",
    "aggregate_root": true,
    "search": "{{ display_name }}",
    "fields": { "name": { "type": "string" } },
    "sidecars": {
      "notes": { "doctype": "core.#{sidecar_doctype}", "column": "target" }
    }
  })
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", host_defn, Facet::RBAC::AuthContext.system))

  host = expect_create_success(Facet::Document::Create.call(db, domain, host_doctype, %({"name": "Host"}), Facet::RBAC::AuthContext.system)).projection
  {host_doctype, sidecar_doctype, host.id}
end

describe "Sidecar route-owned writes" do
  describe "Document::Validation.readonly_write_errors" do
    it "rejects read-only fields by default and exempts only trusted_write_fields" do
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "ValidationFixture",
        "domain": "production",
        "fields": {
          "target": { "type": "reference", "read_only": true, "dangling": true },
          "edited_at": { "type": "datetime", "read_only": true }
        }
      }))
      doc = JSON.parse(%({"target": "hr.Employee.01HOST", "edited_at": "2026-01-01T00:00:00Z"}))

      all_errors = Facet::Document::Validation.readonly_write_errors(doc, defn)
      all_errors.compact_map(&.field).sort!.should eq(["edited_at", "target"])

      trusted_errors = Facet::Document::Validation.readonly_write_errors(doc, defn, trusted_write_fields: Set{"target"})
      trusted_errors.compact_map(&.field).should eq(["edited_at"])
      trusted_errors.first.code.should eq("read_only")
    end

    it "exempts a named replicated field only" do
      defn = Facet::Doctype::DoctypeDefinition.from_json(%({
        "doctype": "ReplicatedFixture",
        "domain": "production",
        "fields": {
          "remote_status": { "type": "string", "replicate": {"via": "target", "field": "status"} },
          "other_status": { "type": "string", "replicate": {"via": "target", "field": "other"} }
        }
      }))
      doc = JSON.parse(%({"remote_status": "open", "other_status": "closed"}))

      errors = Facet::Document::Validation.readonly_write_errors(doc, defn, trusted_write_fields: Set{"remote_status"})
      errors.compact_map(&.field).should eq(["other_status"])
      errors.first.code.should eq("read_only")
    end
  end

  describe "Document::SidecarHandler.create" do
    it "rejects a caller-supplied second read-only field and accepts the route target" do
      with_db do |db|
        host_doctype, _sidecar_doctype, host_id = seed_sidecar_route_writes_fixture(db, "srw")

        rejected = Facet::Document::SidecarHandler.create(
          db, "srw", host_doctype, host_id, "notes",
          JSON.parse(%({"body": "hi", "locked_note": "forged"})),
          Facet::RBAC::AuthContext.system,
        )
        rejected.should be_a(Facet::ServiceError)
        err = rejected.as(Facet::ServiceError)
        err.status.should eq(422)
        details = err.details.not_nil!
        details.any? { |d| d.field == "locked_note" && d.code == "read_only" }.should be_true

        created = Facet::Document::SidecarHandler.create(
          db, "srw", host_doctype, host_id, "notes",
          JSON.parse(%({"body": "hi"})),
          Facet::RBAC::AuthContext.system,
        )
        created.should be_a(Facet::Document::Create::Result)
        projection = created.as(Facet::Document::Create::Result).projection
        content = projection.content.as_h
        content["target"].as_s.should eq("srw.#{host_doctype}.#{host_id}")
        content["body"].as_s.should eq("hi")
        content.has_key?("locked_note").should be_false
      end
    end

    it "returns 400 when the caller supplies the route-owned target column" do
      with_db do |db|
        host_doctype, _sidecar_doctype, host_id = seed_sidecar_route_writes_fixture(db, "srw")

        rejected = Facet::Document::SidecarHandler.create(
          db, "srw", host_doctype, host_id, "notes",
          JSON.parse(%({"body": "hi", "target": "srw.#{host_doctype}.somebody_else"})),
          Facet::RBAC::AuthContext.system,
        )
        rejected.should be_a(Facet::ServiceError)
        err = rejected.as(Facet::ServiceError)
        err.status.should eq(400)
        err.message.should contain("target")
      end
    end
  end
end
