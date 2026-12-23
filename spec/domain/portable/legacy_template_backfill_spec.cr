# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"
require "../../../src/domain"
require "../../../src/domain/portable"
require "../../../src/doctype"
require "../../../src/document"
require "../../../src/mutation/client"
require "../../../src/rbac"

# Regression spec for the post-commit `display_name` backfill of a portable
# import. A stored definition may carry a template tag that renders but that
# root inspection does not support (`macro`). The backfill runs after the
# import committed, so an unhandled `Templating::Error` would report a
# failed import even though the data landed. The backfill must skip the
# refresh and let the import return its result.

private def legacy_macro_definition_json(domain : String, doctype : String) : JSON::Any
  JSON.parse(%({
    "doctype": "#{doctype}",
    "domain": "#{domain}",
    "schema_version": 1,
    "aggregate_root": true,
    "display_name": "{% macro legacy() %}x{% endmacro %}{{ name }}",
    "search": "{{ name }}",
    "fields": {
      "name": {"type": "string"}
    }
  }))
end

private def seed_legacy_source(db, domain : String)
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: domain,
    content: %({"description": "legacy template source"}),
    actioner_id: "system:test",
  )
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{domain}.Widget",
    content: legacy_macro_definition_json(domain, "Widget").to_json,
    meta: %({"parent_id": "#{domain}"}),
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.Widget")
end

describe "portable import legacy template backfill", tags: "db" do
  it "skips the post-commit backfill when root inspection of the stored template fails" do
    with_db do |db|
      bundle : Facet::Domain::Portable::Archive::Bundle?
      portable_reseed_core(db)
      source_domain = "legacysrc#{unique_suffix}"
      target_domain = "legacytgt#{unique_suffix}"
      seed_legacy_source(db, source_domain)

      created = Facet::Document::Create.call(
        db, source_domain, "Widget",
        %({"name": "Acme"}),
        Facet::RBAC::AuthContext.system,
      )
      created.should be_a(Facet::Document::Create::Result)
      doc_id = created.as(Facet::Document::Create::Result).projection.id

      bundle = Facet::Domain::Portable::Export.call(db, source_domain, with_documents: true)
        .as(Facet::Domain::Portable::Export::Result).bundle
      bundle.documents["#{source_domain}.Widget"].size.should eq(1)

      # Store the same legacy definition under the target identity before
      # the import. The merge branch takes the unchanged path, so the
      # authoring gate does not run and the legacy template stays in place.
      bundled_content = bundle.doctypes.first[:entry].content
      target_content = Facet::Domain::Copy.with_derived_operators(
        Facet::Domain::PublishGate.domained_content(bundled_content, target_domain)
      )
      Facet::Mutation::Client.create(
        db, "core", "Domain",
        doc_id: target_domain,
        content: %({"description": "legacy template target"}),
        actioner_id: "system:test",
      )
      Facet::Mutation::Client.create(
        db, "core", "DocType",
        doc_id: "#{target_domain}.Widget",
        content: target_content.to_json,
        meta: %({"parent_id": "#{target_domain}"}),
        actioner_id: "system:test",
      )
      Facet::Doctype::DefinitionStore.invalidate("#{target_domain}.Widget")

      result = Facet::Domain::Portable::Import.call(db, bundle, into: target_domain, merge: true)
      result.should be_a(Facet::Domain::Portable::Import::Result)
      res = result.as(Facet::Domain::Portable::Import::Result)
      res.documents_created.should eq(1)
      res.doctypes_unchanged.should eq(1)

      # The document committed and stays readable after the import returns.
      imported_id = db.query_one(
        "SELECT id FROM projections WHERE domain = $1 AND doc_type = 'Widget' AND deleted_at IS NULL",
        target_domain, as: String)
      imported_id.should eq(Facet::Domain::Portable::Rewrite.leading_segment(doc_id, {source_domain => target_domain}))
      row = Facet::Mutation::Client.fetch_projection(
        db, target_domain, "Widget", imported_id
      )
      row.content["name"].as_s.should eq("Acme")
    ensure
      bundle.try(&.close)
    end
  end
end
