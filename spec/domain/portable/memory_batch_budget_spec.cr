# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"

require "../../../src/domain"
require "../../../src/domain/portable"
require "../../../src/doctype"
require "../../../src/document"
require "../../../src/mutation/client"

class MemoryFailingDiscardWriter < Facet::Domain::Portable::Archive::StreamWriter
  def discard : Nil
    super
    raise "discard failed"
  end
end

private def memory_budget_seed_widget(db, name : String, values : Array(String)) : Nil
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: name,
    content: %({"description": "memory budget #{name}"}),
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
      "search": "{{ reg_no }}",
      "fields": {
        "reg_no": {"type": "string", "unique": true}
      }
    }),
    meta: %({"parent_id": "#{name}"}),
    actioner_id: "system:test",
  )
  values.each_with_index do |value, index|
    Facet::Mutation::Client.create(
      db, name, "Widget",
      doc_id: "#{name}.Widget.#{index + 1}",
      content: %({"reg_no": #{value.to_json}}),
      actioner_id: "system:test",
    )
  end
end

private def memory_budget_seed_publish(db, source : String, target : String) : Nil
  [source, target].each do |domain|
    Facet::Mutation::Client.create(
      db, "core", "Domain",
      doc_id: domain,
      content: %({"description": "publish budget #{domain}"}),
      actioner_id: "system:test",
    )
    Facet::Mutation::Client.create(
      db, "core", "DocType",
      doc_id: "#{domain}.Status",
      content: %({
        "doctype": "Status",
        "domain": "#{domain}",
        "schema_version": 1,
        "fields": {
          "name": {"type": "string"},
          "sort_order": {"type": "integer"}
        }
      }),
      meta: %({"parent_id": "#{domain}"}),
      actioner_id: "system:test",
    )
    Facet::Doctype::DefinitionStore.invalidate("#{domain}.Status")
  end

  [
    {"a", "third", 30},
    {"b", "first", 10},
    {"c", "second", 20},
  ].each do |id, name, order|
    Facet::Mutation::Client.create(
      db, source, "Status",
      doc_id: "#{source}.Status.#{id}",
      content: %({"name": "#{name}", "sort_order": #{order}}),
      actioner_id: "system:test",
    )
  end
  Facet::Mutation::Client.create(
    db, source, "Status",
    doc_id: "#{source}.Status.d",
    content: %({"name": "last", "sort_order": null}),
    actioner_id: "system:test",
  )
end

describe Facet::Domain::Portable::BatchBudget do
  it "stops at the row cap and at the byte cap before the next row" do
    row_limits = Facet::Domain::Portable::BatchBudget::Limits.new(3, 1_000_i64, 1_000_i64)
    rows = row_limits.accumulator("spec rows")
    3.times { rows.add?(100_i64).should be_true }
    rows.add?(100_i64).should be_false
    rows.rows.should eq(3)

    byte_limits = Facet::Domain::Portable::BatchBudget::Limits.new(10, 250_i64, 250_i64)
    bytes = byte_limits.accumulator("spec bytes")
    bytes.add?(100_i64).should be_true
    bytes.add?(100_i64).should be_true
    bytes.add?(100_i64).should be_false
    bytes.bytes.should eq(200_i64)

    expect_raises(Facet::Domain::Portable::BatchBudget::RowTooLarge, /per-row limit/) do
      bytes.add?(251_i64, "large-row")
    end
  end

  it "streams direct export in id order through a lazy spool and refuses an over-limit row", tags: "db" do
    # streams direct export in id order through a lazy spool
    bundle : Facet::Domain::Portable::Archive::Bundle? = nil
    spool_root : String? = nil
    begin
      with_db do |db|
        portable_reseed_core(db)
        memory_budget_seed_widget(db, "bytesrc", ["a", "b", "c", "d", "e", "f"])
        result = Facet::Domain::Portable::Export.call(
          db, "bytesrc",
          with_documents: true,
          batch_size: 10,
          batch_bytes: 256_i64,
          max_row_bytes: 256_i64,
        )
        result.should be_a(Facet::Domain::Portable::Export::Result)
        exported = result.as(Facet::Domain::Portable::Export::Result)
        current_bundle = exported.bundle
        bundle = current_bundle
        current_bundle.documents.should be_a(Facet::Domain::Portable::SpoolDocumentSource)
        root = File.dirname(current_bundle.documents.as(Facet::Domain::Portable::SpoolDocumentSource).root)
        spool_root = root
        Dir.exists?(root).should be_true
        exported.document_count.should eq(6)

        ids = [] of String
        current_bundle.documents.each_doctype do |qualified|
          current_bundle.documents.each_document(qualified) { |document| ids << document.id }
        end
        ids.should eq((1..6).map { |i| "bytesrc.Widget.#{i}" })
      end
    ensure
      if current_bundle = bundle
        current_bundle.close
        current_bundle.close
      end
      if root = spool_root
        Dir.exists?(root).should be_false
      end
    end

    # refuses an over-limit portable export row
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    with_db do |db|
      portable_reseed_core(db)
      memory_budget_seed_widget(db, "bytehard", ["x" * 500])
      result = Facet::Domain::Portable::Export.call(
        db, "bytehard",
        with_documents: true,
        batch_bytes: 128_i64,
        max_row_bytes: 128_i64,
      )
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(422)
      result.as(Facet::ServiceError).message.to_s.should contain("per-row limit")
    end
  end

  it "keeps publish order across ordered keyset byte batches and imports every bulk row across byte chunks", tags: "db" do
    # keeps publish order across ordered keyset byte batches
    with_db do |db|
      portable_reseed_core(db)
      memory_budget_seed_publish(db, "memorysrc", "memorytgt")
      definition = Facet::Doctype::DefinitionStore.fetch(db, "memorytgt.Status")
      definition.should_not be_nil

      created = Facet::Domain::PublishDocuments.import(
        db, "memorysrc", "memorytgt",
        [definition.as(Facet::Doctype::DoctypeDefinition)],
        Facet::Domain::PublishDocuments::Selection.new(["Status"]),
        "system:test",
        batch_size: 10,
        batch_bytes: 256_i64,
        max_row_bytes: 256_i64,
      )
      created.should eq(4)
      # `state` is the creating mutation ULID, which sorts by creation
      # order. `ctid` is not a reliable order: a small row can reuse free
      # space on an earlier page.
      names = db.query_all(
        "SELECT content->>'name' FROM projections " \
        "WHERE domain = 'memorytgt' AND doc_type = 'Status' AND deleted_at IS NULL " \
        "ORDER BY state",
        as: String,
      )
      names.should eq(["first", "second", "third", "last"])
    end

    # imports every bulk row when source and prepared chunks split on bytes
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    bundle : Facet::Domain::Portable::Archive::Bundle? = nil
    begin
      with_db do |db|
        portable_reseed_core(db)
        memory_budget_seed_widget(db, "bulkbytes", ["A", "B", "C", "D", "E", "F"])
        exported = Facet::Domain::Portable::Export.call(db, "bulkbytes", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result)
        bundle = exported.bundle

        result = Facet::Domain::Portable::Import.call(
          db, bundle,
          into: "bulbytetgt",
          bulk_documents: true,
          chunk_size: 10,
          chunk_bytes: 400_i64,
          max_row_bytes: 400_i64,
        )
        result.should be_a(Facet::Domain::Portable::Import::Result)
        result.as(Facet::Domain::Portable::Import::Result).documents_created.should eq(6)
        db.query_one(
          "SELECT count(*) FROM projections WHERE domain = 'bulbytetgt' AND doc_type = 'Widget' AND deleted_at IS NULL",
          as: Int64,
        ).should eq(6)
      end
    ensure
      bundle.try(&.close)
    end
  end

  it "keeps partial split progress and resumes the missing row, and rolls back definitions past the hard byte limit", tags: "db" do
    # keeps partial split progress and resumes only the missing row
    bundle : Facet::Domain::Portable::Archive::Bundle? = nil
    definitions : Facet::Domain::Portable::Archive::Bundle? = nil
    previous_synchronous = Facet::Index::Manager.synchronous?
    begin
      with_db do |db|
        portable_reseed_core(db)
        memory_budget_seed_widget(db, "splitresume", ["A", "B"])
        Facet::Index::Manager.synchronous = true

        definitions = Facet::Domain::Portable::Export.call(db, "splitresume")
          .as(Facet::Domain::Portable::Export::Result).bundle
        Facet::Domain::Portable::Import.call(db, definitions, into: "splittgt")
          .should be_a(Facet::Domain::Portable::Import::Result)
        definition = Facet::Doctype::DefinitionStore.fetch(db, "splittgt.Widget")
        definition.should_not be_nil
        Facet::Index::Manager.sync(db, definition.as(Facet::Doctype::DoctypeDefinition))

        Facet::Mutation::Client.create(
          db, "splittgt", "Widget",
          doc_id: "splittgt.Widget.racer",
          content: %({"reg_no": "B"}),
          actioner_id: "system:test",
        )
        bundle = Facet::Domain::Portable::Export.call(db, "splitresume", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result).bundle

        failure = Facet::Domain::Portable::Import.call(
          db, bundle,
          into: "splittgt",
          bulk_documents: true,
          resume: true,
          chunk_size: 10,
          chunk_bytes: 150_i64,
          max_row_bytes: 150_i64,
        ).as(Facet::Domain::Portable::BulkDocuments::Failure)
        failure.message.should contain("stopped after 1 committed document")
        failure.last_committed.should_not be_nil
        failure.last_committed.as(Facet::Domain::Portable::BulkDocuments::Failure::LastCommitted)
          .doc_id.should eq("splittgt.Widget.1")
        Facet::Util::Projections.exists?(db, "splittgt", "Widget", "splittgt.Widget.1").should be_true
        Facet::Util::Projections.exists?(db, "splittgt", "Widget", "splittgt.Widget.2").should be_false

        Facet::Mutation::Client.delete(db, "splittgt", "Widget", "splittgt.Widget.racer")
        resumed = Facet::Domain::Portable::Import.call(
          db, bundle,
          into: "splittgt",
          bulk_documents: true,
          resume: true,
          chunk_size: 10,
          chunk_bytes: 150_i64,
          max_row_bytes: 150_i64,
        )
        resumed.should be_a(Facet::Domain::Portable::Import::Result)
        resumed.as(Facet::Domain::Portable::Import::Result).documents_created.should eq(1)
        Facet::Util::Projections.exists?(db, "splittgt", "Widget", "splittgt.Widget.2").should be_true
      end
    ensure
      Facet::Index::Manager.synchronous = previous_synchronous
      definitions.try(&.close)
      bundle.try(&.close)
    end

    # rolls back definitions when a bulk row exceeds the hard byte limit
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    bundle2 : Facet::Domain::Portable::Archive::Bundle? = nil
    begin
      with_db do |db|
        portable_reseed_core(db)
        memory_budget_seed_widget(db, "bulkhard", ["x" * 500])
        exported = Facet::Domain::Portable::Export.call(db, "bulkhard", with_documents: true)
          .as(Facet::Domain::Portable::Export::Result)
        bundle2 = exported.bundle

        result = Facet::Domain::Portable::Import.call(
          db, bundle2,
          into: "bulkhardtgt",
          bulk_documents: true,
          chunk_bytes: 128_i64,
          max_row_bytes: 128_i64,
        )
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(422)
        result.as(Facet::ServiceError).message.to_s.should contain("per-row limit")
        Facet::Util::Projections.exists?(db, "core", "Domain", "bulkhardtgt").should be_false
        db.query_one("SELECT count(*) FROM projections WHERE domain = 'bulkhardtgt'", as: Int64).should eq(0)
      end
    ensure
      bundle2.try(&.close)
    end
  end
end

describe Facet::Domain::Portable::SpoolDocumentSource do
  it "removes the spool when writer discard raises" do
    root = File.tempname("facet-spool-discard-spec")
    Dir.mkdir_p(root)
    writer = MemoryFailingDiscardWriter.new(root)

    expect_raises(Exception, "discard failed") do
      Facet::Domain::Portable::SpoolDocumentSource.discard_spool(writer, root)
    end
    Dir.exists?(root).should be_false
  end
end

describe Facet::Domain::Portable::BulkDuplicateTracker, tags: "db" do
  it "keys exact values by doctype and path and drops its temporary table, also after a rollback" do
    # keys exact values by doctype and path and drops its temporary table
    with_db do |db|
      Facet::Database.with_transaction(db) do |txn|
        tracker = Facet::Domain::Portable::BulkDuplicateTracker.new(txn)
        tracker.open
        tracker.insert("one.Widget", "reg_no", "same").should be_true
        tracker.insert("one.Widget", "reg_no", "same").should be_false
        tracker.insert("two.Widget", "reg_no", "same").should be_true
        tracker.insert("one.Widget", "other", "same").should be_true
        tracker.close
      end
      db.query_one(
        "SELECT to_regclass('pg_temp.facet_bulk_unique_seen') IS NOT NULL",
        as: Bool,
      ).should be_false
    end

    # drops the temporary table when Phase A rolls back
    with_db do |db|
      begin
        Facet::Database.with_transaction(db) do |txn|
          tracker = Facet::Domain::Portable::BulkDuplicateTracker.new(txn)
          tracker.open
          tracker.insert("one.Widget", "reg_no", "same")
          raise "rollback spec"
        end
      rescue ex
        ex.message.to_s.should eq("rollback spec")
      end
      db.query_one(
        "SELECT to_regclass('pg_temp.facet_bulk_unique_seen') IS NOT NULL",
        as: Bool,
      ).should be_false
    end
  end
end
