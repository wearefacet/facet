# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"
require "../../../src/domain/portable/export"
require "../../../src/mutation/client"

# Counts source-row decodes without changing the export stream.
module Facet::Domain::Portable::Export
  @@spec_row_decodes = 0_i64

  def self.spec_row_decodes : Int64
    @@spec_row_decodes
  end

  def self.reset_spec_row_decodes : Nil
    @@spec_row_decodes = 0_i64
  end

  private def self.read_row(rs)
    @@spec_row_decodes += 1_i64
    previous_def
  end

  # Exposes the private batch stream to this spec file.
  def self.spec_stream_documents(
    db : DB::Connection,
    qualified_doctype : String,
    limits : Facet::Domain::Portable::BatchBudget::Limits,
    & : Array(Facet::Domain::Portable::Archive::DocumentEntry) ->
  ) : Nil
    stream_documents(db, qualified_doctype, limits) do |documents|
      yield documents
    end
  end
end

private def pe_seed_widget_domain(db, domain : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: domain,
    content: %({"description": "cursor test #{domain}"}),
    actioner_id: "system:test",
  )
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{domain}.Widget",
    content: %({
      "doctype": "Widget",
      "domain": "#{domain}",
      "schema_version": 1,
      "fields": {"name": {"type": "string"}}
    }),
    meta: %({"parent_id": "#{domain}"}),
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.Widget")
end

private def pe_create_doc(db, domain : String, doctype : String, suffix : String, content : String) : String
  id = "#{domain}.#{doctype}.#{suffix}"
  Facet::Mutation::Client.create(
    db, domain, doctype,
    doc_id: id,
    content: content,
    actioner_id: "system:test",
  )
  id
end

private def pe_document_bytes(db, domain : String, ids : Array(String)) : Array(Int64)
  ids.map do |id|
    projection = Facet::Mutation::Client.fetch_projection(db, domain, "Widget", id)
    Facet::Domain::Portable::BatchBudget.document_bytes(id, projection.content, projection.meta)
  end
end

private def pe_stream_batches(db, qualified_doctype : String, limits)
  batches = [] of Array(Facet::Domain::Portable::Archive::DocumentEntry)
  Facet::Domain::Portable::Export.spec_stream_documents(db, qualified_doctype, limits) do |documents|
    batches << documents
  end
  batches
end

private def pe_expect_batches(db, domain : String, batches, expected_ids)
  batches.map { |batch| batch.map(&.id) }.should eq(expected_ids)
  documents = batches.flatten
  documents.map(&.id).should eq(expected_ids.flatten)
  documents.each do |document|
    projection = Facet::Mutation::Client.fetch_projection(db, domain, "Widget", document.id)
    document.entry.content.should eq(projection.content)
    document.entry.meta.should eq(projection.meta)
  end
  documents
end

# The compile-time embed of the project version. `facet version` prints this
# constant and every portable bundle stamps it as `facet_version` — if the
# macro loses `shard.yml`, both silently degrade to `"unknown"`.
describe "FACET_VERSION" do
  it "carries the shard.yml version, not the fallback" do
    FACET_VERSION.should_not eq("unknown")
    FACET_VERSION.should match(/\A\d+\.\d+\.\d+/)
  end
end

describe Facet::Domain::Portable::Export, tags: "db" do
  it "decodes each source row once in one-row byte batches" do
    with_db do |db|
      portable_reseed_core(db)
      domain = "cursor_src"
      pe_seed_widget_domain(db, domain)
      ids = %w[a b c d].map do |suffix|
        pe_create_doc(db, domain, "Widget", suffix, %({"name": "same"}))
      end

      # Domain, doctype, and deleted-row filters still apply to the cursor.
      deleted = pe_create_doc(db, domain, "Widget", "z", %({"name": "deleted"}))
      Facet::Mutation::Client.delete(db, domain, "Widget", deleted, actioner_id: "system:test")
      Facet::Mutation::Client.create(
        db, "core", "DocType",
        doc_id: "#{domain}.Other",
        content: %({
          "doctype": "Other",
          "domain": "#{domain}",
          "schema_version": 1,
          "fields": {"name": {"type": "string"}}
        }),
        meta: %({"parent_id": "#{domain}"}),
        actioner_id: "system:test",
      )
      Facet::Doctype::DefinitionStore.invalidate("#{domain}.Other")
      pe_create_doc(db, domain, "Other", "a", %({"name": "other doctype"}))
      pe_seed_widget_domain(db, "other_src")
      pe_create_doc(db, "other_src", "Widget", "a", %({"name": "other domain"}))

      # Equal JSON envelope sizes make the byte cap retain one row per batch.
      bytes = pe_document_bytes(db, domain, ids)
      bytes.uniq.size.should eq(1)
      limits = Facet::Domain::Portable::BatchBudget::Limits.new(10, bytes.first, bytes.first)

      Facet::Domain::Portable::Export.reset_spec_row_decodes
      batches = pe_stream_batches(db, "#{domain}.Widget", limits)

      documents = pe_expect_batches(db, domain, batches, ids.map { |id| [id] })
      documents.map { |document| Facet::Domain::Portable::BatchBudget.document_bytes(document) }.should eq(bytes)
      Facet::Domain::Portable::Export.spec_row_decodes.should eq(ids.size)
    end
  end
end
