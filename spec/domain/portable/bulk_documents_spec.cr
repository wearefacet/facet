# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"
require "file_utils"

require "../../../src/domain"
require "../../../src/domain/portable"
require "../../../src/doctype"
require "../../../src/doctype/seed"
require "../../../src/document"
require "../../../src/mutation/client"

# Specs for the Phase B failure probe of the bulk documents import
# (`BulkDocuments` through the public `Import.call` route). A failed
# multi-row chunk must leave nothing behind — the probe replays the chunk
# inside one transaction that rolls back — and the failure must name the
# row that failed.
describe Facet::Domain::Portable::BulkDocuments, tags: "db" do
  it "commits nothing from a failed multi-row chunk and names the failing row" do
    path = File.join(Dir.tempdir, "facet-portable-bulk-spec-#{Random::Secure.hex(8)}")
    bundle : Facet::Domain::Portable::Archive::Bundle? = nil
    Dir.mkdir_p(path)
    begin
      with_db do |db|
        portable_reseed_core(db)
        seed_unique_widget_domain(db, "midsrc")

        bundle = Facet::Domain::Portable::Export.call(db, "midsrc", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle
        docs = bundle.documents["midsrc.Widget"]

        # The disk round-trip in natural id order — row 2 is the shard's
        # second line, the label the failure message carries.
        written = Facet::Domain::Portable::Archive.write(bundle, path)
        loaded = Facet::Domain::Portable::Archive.read(written)

        # First run: row 3 alone — the target stands without rows 1 and 2.
        docs.reject! { |doc| doc.id != "midsrc.Widget.3" }
        first = Facet::Domain::Portable::Import.call(
          db, bundle, into: "midtgt", bulk_documents: true, chunk_size: 3).as(Facet::Domain::Portable::Import::Result)
        first.documents_created.should eq(1)

        # A stored row now holds the value row 2 writes — the stored
        # collision the unique index catches mid-chunk.
        Facet::Mutation::Client.create(
          db, "midtgt", "Widget",
          doc_id: "midtgt.Widget.racer",
          content: %({"reg_no": "B-002"}),
          actioner_id: "system:test",
        )

        # Second run: the full bundle from disk in one chunk — row 1
        # replays before row 2 hits the unique index.
        failure = Facet::Domain::Portable::Import.call(
          db, loaded, into: "midtgt", bulk_documents: true, resume: true, chunk_size: 3).as(Facet::Domain::Portable::BulkDocuments::Failure)

        failure.domain.should eq("midtgt")
        failure.status.should eq(422)
        failure.message.should contain("reg_no")
        failure.message.should contain("documents/midsrc.Widget/00000.jsonl:line 2")
        failure.message.should contain("stopped after 0 committed documents")

        # Nothing from the failed chunk persisted — not row 1, which the
        # probe replayed before row 2 failed, and not row 2.
        Facet::Util::Projections.exists?(db, "midtgt", "Widget", "midtgt.Widget.1").should be_false
        Facet::Util::Projections.exists?(db, "midtgt", "Widget", "midtgt.Widget.2").should be_false
        Facet::Util::Projections.exists?(db, "midtgt", "Widget", "midtgt.Widget.3").should be_true
        Facet::Util::Projections.exists?(db, "midtgt", "Widget", "midtgt.Widget.racer").should be_true

        # The mutation log agrees: only run 1's row 3 stands.
        db.query_one(
          "SELECT count(*) FROM mutations WHERE domain = $1 AND doc_type = 'Widget' " \
          "AND actioner_id = 'system:import'",
          "midtgt", as: Int64).should eq(1)
      end
    ensure
      bundle.try(&.close)
      FileUtils.rm_r(path) if Dir.exists?(path)
    end
  end
end

# Seeds a domain whose `Widget` doctype carries a unique string field and
# three rows — the same shape the import bulk specs import.
private def seed_unique_widget_domain(db, name : String)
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
