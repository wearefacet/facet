# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Shared seed helpers for the portable-domain (import/export) specs.
# Each example re-seeds the core doctypes (`core.DocType`, `core.Domain`,
# `core.DocumentView`, `core.CollectionView`) since the global per-spec
# truncation wipes them.

# Re-registers the core doctypes that the global truncation wiped.
def portable_reseed_core(db)
  restore_seeded_baseline(db)
  Facet::Doctype::DefinitionStore.cache.clear
end

# Creates a small `name` domain with two doctypes: `Widget` (aggregate
# root) and `WidgetNote` (composition child). `WidgetNote` references its
# parent via a `reference` field whose value is a qualified document id
# (`<name>.Widget.<id>`), so a `--into` rename must rewrite both the
# document ids and every embedded reference token.
def portable_seed_doc_shaped_domain(db, name : String)
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: name,
    content: %({"description": "doc test #{name}", "color": "#abc123"}),
    actioner_id: "system:test",
  )

  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{name}.Widget",
    content: %({
      "doctype": "Widget",
      "domain": "#{name}",
      "schema_version": 1,
      "display_name": "{{ name }}",
      "fields": {
        "name": {"type": "string"}
      }
    }),
    meta: %({"parent_id": "#{name}"}),
    actioner_id: "system:test",
  )

  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{name}.WidgetNote",
    content: %({
      "doctype": "WidgetNote",
      "domain": "#{name}",
      "schema_version": 1,
      "display_name": "{{ widget }}",
      "fields": {
        "body": {"type": "string"},
        "widget": {"type": "reference", "doctype": "#{name}.Widget"}
      }
    }),
    meta: %({"parent_id": "#{name}"}),
    actioner_id: "system:test",
  )

  Facet::Mutation::Client.create(
    db, name, "Widget",
    doc_id: "#{name}.Widget.1",
    content: %({"name": "Acme Widget"}),
    actioner_id: "system:test",
  )

  Facet::Mutation::Client.create(
    db, name, "WidgetNote",
    doc_id: "#{name}.Widget.note_a1",
    content: %({"body": "hello", "widget": "#{name}.Widget.1"}),
    meta: %({"parent_id": "#{name}.Widget.note_a1"}),
    actioner_id: "system:test",
  )
end
