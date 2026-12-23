# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"

require "../../../src/domain"
require "../../../src/domain/portable"
require "../../../src/doctype"
require "../../../src/doctype/seed"
require "../../../src/document"
require "../../../src/mutation/client"
require "../../../src/rbac"

# Specs for the schema gate on the portable-domain import door (F09-01).
# A bundled row bypassed `Document::Validation` entirely, so an enum value
# outside the declared set, an undeclared field, or a missing default landed
# in a live domain — a state the REST write door refuses with 422.
#
# Reference existence stays unenforced on purpose: a domain may be imported
# in several parts, so a row may name a target that lands in a later bundle.
# The last example pins that tolerance.
#
# Each example re-seeds the core doctypes (the global per-spec truncation
# wipes them) and builds its bundle in memory — no fixture files.

private def schema_reseed_core(db)
  restore_seeded_baseline(db)
  Facet::Doctype::DefinitionStore.cache.clear
end

# Wraps raw content/meta into a bundle entry.
private def schema_entry(content : String, meta : String = "{}") : Facet::Domain::Portable::Archive::Entry
  Facet::Domain::Portable::Archive::Entry.new(JSON.parse(content), JSON.parse(meta))
end

# An in-memory bundle for `domain` with one doctype and the given document
# rows.
private def schema_bundle(
  domain : String,
  doctype_content : String,
  documents : Hash(String, Array(Facet::Domain::Portable::Archive::DocumentEntry)),
) : Facet::Domain::Portable::Archive::Bundle
  Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: domain,
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: schema_entry(%({"description": "schema gate bundle", "color": "#123456"})),
    doctypes: [{doctype: "#{domain}.Widget", entry: schema_entry(doctype_content)}],
    document_views: {} of String => Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry}),
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    documents: documents,
  )
end

# One bundled document row: `id` is the bundle-relative document id.
private def schema_document(qualified : String, id : String, content : String) : Hash(String, Array(Facet::Domain::Portable::Archive::DocumentEntry))
  {qualified => [Facet::Domain::Portable::Archive::DocumentEntry.new(id, schema_entry(content))]}
end

# A Widget doctype with an enum, a required field with a default, and a
# reference to a sibling doctype that this bundle does not carry.
SCHEMA_WIDGET_DEF = %({
  "doctype": "Widget",
  "domain": "schemasrc",
  "schema_version": 1,
  "search": "{{ name }}",
  "fields": {
    "name": {"type": "string", "required": true},
    "status": {"type": "enum", "values": [{"key": "active"}, {"key": "archived"}]},
    "qty": {"type": "integer", "default": 1},
    "owner": {"type": "reference", "doctype": "schemasrc.Partner"}
  }
})

describe "Domain::Portable import schema gate (F09-01)", tags: "db" do
  it "refuses a row whose enum value is outside the declared set (422, names the row)" do
    with_db do |db|
      schema_reseed_core(db)

      bundle = schema_bundle("schemasrc", SCHEMA_WIDGET_DEF,
        schema_document("schemasrc.Widget", "schemasrc.Widget.bad_status", %({"name": "W", "status": "not-a-status"})))

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should contain("schemasrc.Widget")
      err.message.should contain("schemasrc.Widget.bad_status")
      err.message.should contain("Schema validation failed")
      err.message.should contain("not-a-status")

      # All-or-nothing: no document row landed, and the doctype rolled back
      # with it.
      db.query_one(
        "SELECT count(*) FROM projections WHERE domain = 'schemasrc' AND doc_type = 'Widget'",
        as: Int64
      ).should eq(0)
    end
  end

  it "refuses a row carrying an undeclared field (422)" do
    with_db do |db|
      schema_reseed_core(db)

      bundle = schema_bundle("schemasrc", SCHEMA_WIDGET_DEF,
        schema_document("schemasrc.Widget", "schemasrc.Widget.bogus", %({"name": "W", "bogus_field": 42})))

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should contain("schemasrc.Widget.bogus")
      err.message.should contain("Schema validation failed")
      # The write door names the offending key in `details[].field`, not in
      # the headline — the import keeps that shape.
      err.details.not_nil!.first.field.should eq("bogus_field")
    end
  end

  it "refuses a row missing a required field (422)" do
    with_db do |db|
      schema_reseed_core(db)

      bundle = schema_bundle("schemasrc", SCHEMA_WIDGET_DEF,
        schema_document("schemasrc.Widget", "schemasrc.Widget.no_name", %({"status": "active"})))

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should contain("no_name")
      err.message.should contain("name")
    end
  end

  it "applies a declared default the bundle omitted (the row lands with the default)" do
    with_db do |db|
      schema_reseed_core(db)

      bundle = schema_bundle("schemasrc", SCHEMA_WIDGET_DEF,
        schema_document("schemasrc.Widget", "schemasrc.Widget.defaulted", %({"name": "W", "status": "active"})))

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::Domain::Portable::Import::Result)
      result.as(Facet::Domain::Portable::Import::Result).documents_created.should eq(1)

      db.query_one(
        "SELECT content->>'qty' FROM projections WHERE domain = 'schemasrc' AND doc_type = 'Widget' AND id = 'schemasrc.Widget.defaulted'",
        as: String
      ).should eq("1")
    end
  end

  # Regression: the schema gate hydrates the currency registry before it
  # runs `Document::Validation`. The money type's `registered?` rule reads
  # the in-process snapshot, and a CLI import process never warmed it — the
  # first version of this gate refused every bundled money value with
  # "must be a registered currency" (observed on the e2e fixture import).
  it "accepts a bundled money value once the registry is hydrated" do
    with_db do |db|
      schema_reseed_core(db)

      money_def = %({
        "doctype": "Widget",
        "domain": "schemasrc",
        "schema_version": 1,
        "fields": {
          "name": {"type": "string", "required": true},
          "price": {"type": "money"}
        }
      })
      bundle = schema_bundle("schemasrc", money_def,
        schema_document("schemasrc.Widget", "schemasrc.Widget.priced", %({"name": "W", "price": {"value": "12.50", "currency": "USD"}})))

      # A cold registry is the CLI import's starting state: `registered?`
      # reads only the in-process snapshot, which a fresh process has not
      # loaded. The spec truncation also wiped the seeded `core.Currency`
      # rows, so create the ticker the bundle uses.
      Facet::Doctype::Seed.ensure_doctype(db, "core", "Currency")
      Facet::Document::Create.create_from_parsed(
        db,
        "core",
        "Currency",
        JSON.parse(%({"ticker": "USD", "name": "US Dollar", "symbol": "$", "digits": 2})),
        Facet::RBAC::AuthContext.system,
        "system",
        doc_id: "USD",
        skip_authorization: true,
      ).should be_a(Facet::Document::Create::Result)
      Facet::Util::Currency.reset!
      Facet::Currency::Registry.mark_stale

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::Domain::Portable::Import::Result)
      result.as(Facet::Domain::Portable::Import::Result).documents_created.should eq(1)

      db.query_one(
        "SELECT content->'price'->>'currency' FROM projections WHERE domain = 'schemasrc' AND doc_type = 'Widget' AND id = 'schemasrc.Widget.priced'",
        as: String
      ).should eq("USD")
    end
  end

  # Regression: an export with `--with-documents` captures the stored
  # content verbatim, and a `data` field always carries its computed value
  # once the source's Lua compute pass has run. The import is a system
  # write (`allow_system_writes: true`), so the snapshot lands the value —
  # the first version of the schema gate refused every such row with "is
  # computed (data) and should not be set".
  it "lands a bundled row that carries a computed (data) value" do
    with_db do |db|
      schema_reseed_core(db)

      computed_def = %({
        "doctype": "Widget",
        "domain": "schemasrc",
        "schema_version": 1,
        "search": "{{ name }}",
        "fields": {
          "name": {"type": "string", "required": true},
          "progress": {"type": "data", "compute": "widget_progress"}
        },
        "script": "local export = {}\\nfunction export.compute_widget_progress(ctx) return ctx.root.progress or '' end\\nreturn export"
      })
      bundle = schema_bundle("schemasrc", computed_def,
        schema_document("schemasrc.Widget", "schemasrc.Widget.computed", %({"name": "W", "progress": "stored-computed"})))

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::Domain::Portable::Import::Result)
      result.as(Facet::Domain::Portable::Import::Result).documents_created.should eq(1)

      db.query_one(
        "SELECT content->>'progress' FROM projections WHERE domain = 'schemasrc' AND doc_type = 'Widget' AND id = 'schemasrc.Widget.computed'",
        as: String
      ).should eq("stored-computed")
    end
  end

  it "imports a row whose reference target has not landed yet (multi-part import stays legal)" do
    with_db do |db|
      schema_reseed_core(db)

      # `owner` names a Partner document that this bundle does not carry —
      # a later part brings it. The schema gate must not refuse it.
      bundle = schema_bundle("schemasrc", SCHEMA_WIDGET_DEF,
        schema_document("schemasrc.Widget", "schemasrc.Widget.dangling", %({"name": "W", "status": "active", "owner": "schemasrc.Partner.1"})))

      result = Facet::Domain::Portable::Import.call(db, bundle)
      result.should be_a(Facet::Domain::Portable::Import::Result)
      result.as(Facet::Domain::Portable::Import::Result).documents_created.should eq(1)

      db.query_one(
        "SELECT content->>'owner' FROM projections WHERE domain = 'schemasrc' AND doc_type = 'Widget' AND id = 'schemasrc.Widget.dangling'",
        as: String
      ).should eq("schemasrc.Partner.1")
    end
  end
end
