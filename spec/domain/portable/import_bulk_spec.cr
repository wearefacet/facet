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

# Specs for the two-phase bulk documents import (`BulkDocuments`) — the
# path `facet domain:import --with-documents` takes on a fresh target.
# Covers the chunked happy path (with the derived projection columns and
# the mutation rows), the Phase A all-or-nothing refusal, the Phase B
# failure plus `--resume` convergence to the clean-run end state, and the
# merge document cap.
private def reset_import_bulk_state
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

describe Facet::Domain::Portable::Import, tags: "db" do
  describe "bulk documents (two-phase)" do
    it "imports chunked rows, refuses Phase A and caps, resumes Phase B, and matches projections" do
      # lands chunked rows with derived projection columns and system:import mutations
      with_db do |db|
        bundle : Facet::Domain::Portable::Archive::Bundle?
        portable_reseed_core(db)
        portable_seed_doc_shaped_domain(db, "bulksrc")

        bundle = Facet::Domain::Portable::Export.call(db, "bulksrc", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle

        result = Facet::Domain::Portable::Import.call(
          db, bundle, into: "bulktgt", bulk_documents: true, chunk_size: 1).as(Facet::Domain::Portable::Import::Result)
        result.documents_created.should eq(2)

        widget = Facet::Mutation::Client.fetch_projection(db, "bulktgt", "Widget", "bulktgt.Widget.1")
        widget.content["name"].as_s.should eq("Acme Widget")
        # The display_name GUC was staged per row inside the folded
        # insert — the projection carries the template's render.
        widget.display_name.should eq("Acme Widget")

        note = Facet::Mutation::Client.fetch_projection(db, "bulktgt", "WidgetNote", "bulktgt.Widget.note_a1")
        note.content["widget"].as_s.should eq("bulktgt.Widget.1")
        note.display_name.should_not be_nil
        # The reference field produced a link row, rewritten to the
        # target domain.
        note.links.to_s.should contain("bulktgt.Widget.1")

        # Every mutation row is a create by the import actioner.
        db.query_one(
          "SELECT count(*) FROM mutations WHERE domain = $1 AND doc_type = 'Widget' " \
          "AND action = 'create' AND actioner_id = 'system:import'",
          "bulktgt", as: Int64).should eq(1)
        db.query_one(
          "SELECT count(*) FROM mutations WHERE domain = $1 AND doc_type = 'WidgetNote' " \
          "AND action = 'create' AND actioner_id = 'system:import'",
          "bulktgt", as: Int64).should eq(1)
      ensure
        bundle.try(&.close)
      end

      # refuses a Phase A schema violation and writes nothing (all-or-nothing)
      reset_import_bulk_state
      path = File.join(Dir.tempdir, "facet-portable-bulk-spec-#{Random::Secure.hex(8)}")
      Dir.mkdir_p(path)
      begin
        with_db do |db|
          bundle : Facet::Domain::Portable::Archive::Bundle?
          portable_reseed_core(db)
          portable_seed_doc_shaped_domain(db, "gatesrc")

          bundle = Facet::Domain::Portable::Export.call(db, "gatesrc", with_documents: true)
            .as(Facet::Domain::Portable::Export::Result).bundle

          # A row whose string field carries a number — the schema gate
          # refuses it in Phase A, before any write.
          bad = Facet::Domain::Portable::Archive::DocumentEntry.new(
            "gatesrc.Widget.bad",
            Facet::Domain::Portable::Archive::Entry.new(JSON.parse(%({"name": 42})), JSON.parse(%({}))),
          )
          bundle.documents["gatesrc.Widget"] << bad

          # The refusal names the shard file and the row's line number.
          written = Facet::Domain::Portable::Archive.write(bundle, path)
          loaded = Facet::Domain::Portable::Archive.read(written)

          result = Facet::Domain::Portable::Import.call(db, loaded, into: "gatetgt", bulk_documents: true)
          error = result.as(Facet::ServiceError)
          error.status.should eq(422)
          error.message.should contain("documents/gatesrc.Widget/00000.jsonl:line 2")

          # Nothing landed: not the definitions, not the rows.
          Facet::Util::Projections.exists?(db, "core", "Domain", "gatetgt").should be_false
          db.query_one("SELECT count(*) FROM projections WHERE domain = $1", "gatetgt", as: Int64).should eq(0)
        ensure
          bundle.try(&.close)
        end
      ensure
        FileUtils.rm_r(path) if Dir.exists?(path)
      end

      # refuses an in-bundle duplicate under a unique field in Phase A
      reset_import_bulk_state
      with_db do |db|
        bundle : Facet::Domain::Portable::Archive::Bundle?
        portable_reseed_core(db)
        seed_unique_widget_domain(db, "dupsrc")

        bundle = Facet::Domain::Portable::Export.call(db, "dupsrc", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle

        # A second row carrying the same reg_no — caught by the
        # in-memory set before any write.
        dup = Facet::Domain::Portable::Archive::DocumentEntry.new(
          "dupsrc.Widget.bad",
          Facet::Domain::Portable::Archive::Entry.new(JSON.parse(%({"reg_no": "A-001"})), JSON.parse(%({}))),
        )
        bundle.documents["dupsrc.Widget"] << dup

        result = Facet::Domain::Portable::Import.call(db, bundle, into: "duptgt", bulk_documents: true)
        error = result.as(Facet::ServiceError)
        error.status.should eq(422)
        error.message.should contain("reg_no")
        error.message.should contain("the bundle carries this value more than once")

        Facet::Util::Projections.exists?(db, "core", "Domain", "duptgt").should be_false
        db.query_one("SELECT count(*) FROM projections WHERE domain = $1", "duptgt", as: Int64).should eq(0)
      ensure
        bundle.try(&.close)
      end

      # resumes a failed Phase B and converges to the clean-run end state
      reset_import_bulk_state
      with_db do |db|
        bundle : Facet::Domain::Portable::Archive::Bundle?
        portable_reseed_core(db)
        seed_unique_widget_domain(db, "resumesrc")

        bundle = Facet::Domain::Portable::Export.call(db, "resumesrc", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle
        widgets = bundle.documents["resumesrc.Widget"]
        row3 = widgets.find! { |doc| doc.id == "resumesrc.Widget.3" }
        widgets.reject! { |doc| doc.id == "resumesrc.Widget.3" }

        # First run: rows 1 and 2 land, one row per chunk.
        first = Facet::Domain::Portable::Import.call(
          db, bundle, into: "resumetgt", bulk_documents: true, chunk_size: 1).as(Facet::Domain::Portable::Import::Result)
        first.documents_created.should eq(2)

        # A stored row now holds the value row 3 would write — the
        # racing writer the unique index catches in Phase B.
        Facet::Mutation::Client.create(
          db, "resumetgt", "Widget",
          doc_id: "resumetgt.Widget.stored",
          content: %({"reg_no": "C-003"}),
          actioner_id: "system:test",
        )

        widgets << row3
        failure = Facet::Domain::Portable::Import.call(
          db, bundle, into: "resumetgt", bulk_documents: true, resume: true, chunk_size: 1).as(Facet::Domain::Portable::BulkDocuments::Failure)
        failure.domain.should eq("resumetgt")
        failure.message.should contain("reg_no")
        failure.message.should contain("stopped after 0 committed documents")

        # The failure leaves the domain standing with the rows committed
        # before it — and nothing else.
        db.query_one(
          "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = 'Widget' AND deleted_at IS NULL",
          "resumetgt", as: Int64).should eq(3)

        # Tombstone the racing row — the partial unique index stops
        # seeing it — and resume. The skipped ids stay, row 3 lands.
        Facet::Mutation::Client.delete(db, "resumetgt", "Widget", "resumetgt.Widget.stored")

        third = Facet::Domain::Portable::Import.call(
          db, bundle, into: "resumetgt", bulk_documents: true, resume: true, chunk_size: 1).as(Facet::Domain::Portable::Import::Result)
        third.documents_created.should eq(1)

        # The end state equals a clean run of the full bundle.
        clean = Facet::Domain::Portable::Import.call(
          db, bundle, into: "cleantgt", bulk_documents: true).as(Facet::Domain::Portable::Import::Result)
        clean.documents_created.should eq(3)

        live_rows(db, "resumetgt").should eq(live_rows(db, "cleantgt"))
      ensure
        bundle.try(&.close)
      end

      # refuses a merge import above the document cap
      reset_import_bulk_state
      with_db do |db|
        bundle : Facet::Domain::Portable::Archive::Bundle?
        portable_reseed_core(db)
        portable_seed_doc_shaped_domain(db, "capsrc")

        bundle = Facet::Domain::Portable::Export.call(db, "capsrc", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle

        Facet::Domain::Portable::Import.call(db, bundle, into: "captgt")
          .as(Facet::Domain::Portable::Import::Result)

        result = Facet::Domain::Portable::Import.call(
          db, bundle, into: "captgt", merge: true, merge_document_cap: 1)
        error = result.as(Facet::ServiceError)
        error.status.should eq(422)
        error.message.should contain("capped at 1")
        error.message.should contain("use a fresh import")
      ensure
        bundle.try(&.close)
      end

      # writes byte-identical projections to the per-row path
      reset_import_bulk_state
      with_db do |db|
        bundle : Facet::Domain::Portable::Archive::Bundle?
        portable_reseed_core(db)
        portable_seed_doc_shaped_domain(db, "idmsrc")

        bundle = Facet::Domain::Portable::Export.call(db, "idmsrc", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle

        # The per-row path: a merge import re-uses `create_document`, one
        # statement per row with the projection GUCs.
        Facet::Domain::Portable::Import.call(db, bundle, into: "rowtgt", merge: true)
          .as(Facet::Domain::Portable::Import::Result)

        # The set-based bulk path: one multi-row statement per chunk, the
        # projection values carried in the `projection_*` columns.
        Facet::Domain::Portable::Import.call(db, bundle, into: "settgt", bulk_documents: true)
          .as(Facet::Domain::Portable::Import::Result)

        projection_columns(db, "rowtgt").should eq(projection_columns(db, "settgt"))
      ensure
        bundle.try(&.close)
      end
    end
  end
end

# Seeds a domain whose `Widget` doctype carries a unique string field and
# three rows. The resume and in-bundle-duplicate specs import it.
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

# The live rows of one domain's Widget doctype, as (relative id, content)
# pairs in id order — the shape the resume spec compares against the
# clean run. The domain segment is stripped because the two domains hold
# the same rows under different prefixes.
private def live_rows(db, domain : String)
  rows = [] of {String, String}
  db.query(
    "SELECT id, content::text FROM projections WHERE domain = $1 AND doc_type = 'Widget' " \
    "AND deleted_at IS NULL ORDER BY id",
    domain,
  ) do |rs|
    rs.each do
      id = rs.read(String)
      relative = id.partition('.')[2]
      rows << {relative.empty? ? id : relative, rs.read(String)}
    end
  end
  rows
end

# Every live row's derived columns, keyed by relative id — the shape the
# byte-identical spec compares between the per-row and the set-based
# write paths. Timestamps are excluded (the two runs happen at different
# wall times); `version` and `state` differ by construction (the set-based
# path generates its own mutation ids), so the comparison covers the
# columns the projection trigger derives: content, meta, links, search,
# and display_name, plus the actor columns both paths must stamp from
# `actioner_id`. Every stored token carries the target domain prefix,
# so it is stripped for the comparison too.
private def projection_columns(db, domain : String)
  rows = {} of String => {String, String, String, String, String, String, String}
  db.query(
    "SELECT id, content::text, meta::text, links::text, coalesce(search, ''), coalesce(display_name, ''), coalesce(created_by, ''), coalesce(last_updated_by, '') " \
    "FROM projections WHERE domain = $1 AND deleted_at IS NULL ORDER BY id",
    domain,
  ) do |rs|
    rs.each do
      id = rs.read(String)
      relative = id.partition('.')[2]
      rows[relative.empty? ? id : relative] = {
        strip_domain(rs.read(String), domain),
        strip_domain(rs.read(String), domain),
        strip_domain(rs.read(String), domain),
        rs.read(String),
        rs.read(String),
        rs.read(String),
        rs.read(String),
      }
    end
  end
  rows
end

# Replaces every `#{domain}.` token in a stored JSON text with `D.` — the
# domain prefix is the only difference between two same-shaped rows that
# landed under different domain names.
private def strip_domain(text : String, domain : String) : String
  text.gsub("#{domain}.", "D.")
end
