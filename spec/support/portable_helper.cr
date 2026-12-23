# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../src/domain/portable/export"
require "../../src/domain/portable/archive"
require "json"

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

# Creates a unique-named domain with a `Widget` doctype (unique `reg_no`)
# and three Widget documents.
def seed_unique_widget_domain(db, name : String)
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: name,
    content: %({"description": "unique test #{name}", "color": "#abc123"}),
    actioner_id: "system:test",
  )
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{name}.Widget",
    content: %({
      "doctype": "Widget",
      "domain": "#{name}",
      "schema_version": 1,
      "display_name": "{{ reg_no }}",
      "fields": {
        "reg_no": {"type": "string", "unique": true}
      }
    }),
    meta: %({"parent_id": "#{name}"}),
    actioner_id: "system:test",
  )
  {"1" => "A-001", "2" => "B-002", "3" => "C-003"}.each do |n, reg|
    Facet::Mutation::Client.create(
      db, name, "Widget",
      doc_id: "#{name}.Widget.#{n}",
      content: %({"reg_no": "#{reg}"}),
      actioner_id: "system:test",
    )
  end
end

# Builds a portable archive entry from raw content/meta JSON strings.
def archive_entry(content : String, meta : String = "{}") : Facet::Domain::Portable::Archive::Entry
  Facet::Domain::Portable::Archive::Entry.new(JSON.parse(content), JSON.parse(meta))
end

# Exports a live domain as a bundle directory under `root` and returns the
# bundle path.
def watcher_write_bundle(db, domain, root) : String
  result = Facet::Domain::Portable::Export.call(db, domain, with_documents: true)
  result = result.as(Facet::Domain::Portable::Export::Result)
  begin
    path = File.join(root, domain)
    Facet::Domain::Portable::Archive.write(result.bundle, path)
    path
  ensure
    result.bundle.close
  end
end

# Wraps one document in the archive document map shape.
def archive_documents(qualified : String, id : String, content : String) : Hash(String, Array(Facet::Domain::Portable::Archive::DocumentEntry))
  {qualified => [Facet::Domain::Portable::Archive::DocumentEntry.new(id, archive_entry(content))]}
end

# Reads a RoleTemplate projection content by template name.
def role_template_row(db, name : String) : JSON::Any?
  db.query_one?("SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' AND id = $1 AND deleted_at IS NULL", "iam.RoleTemplate.#{name}", as: JSON::Any)
end

# Runs `times` synchronous watcher polls.
def watcher_polls(watcher, times = 2) : Nil
  times.times { watcher.sync_now }
end

# Writes a watcher fixture file.
def watcher_touch_file(path : String, content : String) : Nil
  File.write(path, content)
end
