# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"

require "../../src/package"
require "../../src/doctype/seed"
require "../../src/domain"

# F12-N2: a clean draft round-trip must not mark a packaged doctype as
# drifted. The install path stores the raw bundle content; the publish
# path stores the `DoctypeDefinition` re-serialization, which materializes
# `aggregate_root`, `actions`, and the field defaults. The package
# fingerprint canonicalizes both through the struct, so one definition
# gets one fingerprint.

def pkg_fp_reseed(db)
  restore_seeded_baseline(db)
  Facet::Doctype::Seed.ensure_doctype_definition(db, "core", "InstalledPackage")
  Facet::Doctype::DefinitionStore.cache.clear
end

# A minimal hand-authored doctype: no `aggregate_root`, no `actions`, no
# field defaults. The struct writer adds all three on publish.
PKG_FP_WIDGET = %({
  "doctype": "Widget",
  "domain": "pkgsrc",
  "schema_version": 1,
  "search": "{{ name }}",
  "fields": {"name": {"type": "string"}}
})

def pkg_fp_envelope(version : String) : Facet::Package::Archive::Envelope
  yaml = <<-YAML
    format: 1
    name: pkgfp
    version: #{version}
    title: pkgfp title
    summary: pkgfp summary
    publisher: amplitude
    license: Apache-2.0
    facet: ">=0.0.0"
    provides:
      domains: [pkgsrc]
    requires:
      domains: [iam]
    YAML
  manifest = Facet::Package::Manifest.parse(yaml)

  widget_entry = Facet::Domain::Portable::Archive::Entry.new(
    JSON.parse(PKG_FP_WIDGET), JSON.parse(%({"parent_id": "pkgsrc"})))
  domain_entry = Facet::Domain::Portable::Archive::Entry.new(
    JSON.parse(%({"description": "package bundle pkgsrc"})), JSON.parse(%({})))
  bundle = Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: "pkgsrc",
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: domain_entry,
    doctypes: [{doctype: "pkgsrc.Widget", entry: widget_entry}],
    document_views: {} of String => Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry}),
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    role_templates: [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
  )
  Facet::Package::Archive::Envelope.new(
    manifest, [Facet::Package::Archive::DomainEntry.new("pkgsrc", bundle)],
    [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
    [] of Facet::Package::Archive::Role,
    [] of Facet::Package::Archive::App,
    {} of String => Array(Facet::Domain::Portable::Archive::DocumentEntry), nil,
  )
end

module Facet
  module Package
    describe "Package fingerprint (F12-N2)" do
      it "fingerprints the raw and struct-canonical shapes of one definition the same" do
        raw = JSON.parse(PKG_FP_WIDGET)
        canonical = JSON.parse(Doctype::DoctypeDefinition.from_json(raw).to_json)

        # The struct writer materializes the defaults the raw bundle omits.
        canonical.as_h.has_key?("aggregate_root").should be_true
        canonical.as_h.has_key?("actions").should be_true
        canonical["fields"]["name"].as_h.has_key?("required").should be_true

        Domain::Portable::Import.doctype_fingerprint(raw)
          .should eq(Domain::Portable::Import.doctype_fingerprint(canonical))
      end

      it "keeps the legacy fingerprint of a struct-form definition" do
        # A bundle exported from a live domain already carries the struct
        # form. Its stored fingerprint must not change, or every installed
        # package would report a one-time drift after the upgrade.
        canonical = JSON.parse(Doctype::DoctypeDefinition.from_json(JSON.parse(PKG_FP_WIDGET)).to_json)

        Domain::Portable::Import.doctype_fingerprint(canonical)
          .should eq(Domain::Portable::Import.fingerprint(canonical))
      end

      it "reports no drift after a clean draft round-trip on a packaged domain", tags: "db" do
        with_db do |db|
          pkg_fp_reseed(db)
          Install.call(db, pkg_fp_envelope("1.0.0")).should be_a(Install::Result)

          # The install stored the raw bundle content: no materialized
          # defaults.
          before = db.query_one(
            "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
            "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
            as: JSON::Any)
          before.as_h.has_key?("aggregate_root").should be_false

          # Branch a draft, change nothing, publish back over the live
          # domain.
          draft = Domain::Draft.create_from(db, "pkgsrc", "user-1")
          draft.should be_a(Domain::Draft::Result)
          draft_id = draft.as(Domain::Draft::Result).projection.id

          published = Domain::Publish.call(db, draft_id, "pkgsrc", overwrite: true)
          published.should be_a(Domain::Publish::Result)

          # The publish re-serialized through the struct: the defaults are
          # now materialized, so the stored content differs from the
          # install's raw content.
          after = db.query_one(
            "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
            "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
            as: JSON::Any)
          after.as_h.has_key?("aggregate_root").should be_true
          after.as_h.has_key?("actions").should be_true

          # The fingerprint canonicalizes both shapes, so the clean
          # round-trip is not drift.
          plan = Upgrade.plan(db, pkg_fp_envelope("2.0.0"))
          ok = plan.should be_a(Upgrade::Plan)
          ok.drift.should be_empty
        end
      end
    end
  end
end
