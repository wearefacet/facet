# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/domain"

# Counts source-row decodes without changing the publish stream.
module Facet::Domain::PublishDocuments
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
    draft_domain_id : String,
    definition : Facet::Doctype::DoctypeDefinition,
    limits : Facet::Domain::Portable::BatchBudget::Limits,
    & : Array(Facet::Domain::Portable::Archive::DocumentEntry) ->
  ) : Nil
    stream_documents(db, draft_domain_id, definition, limits) do |documents|
      yield documents
    end
  end
end

# Publishing a draft carries documents only when the caller selects the
# doctypes to import. A fresh publish may import any draft doctype; an
# overwrite publish may import only the doctypes the live target does not
# define yet. These specs pin the selection, the refusals, and the data that
# lands on the target.

private def pd_reset_scenario : Nil
  with_db do |db|
    db.exec(SeededBaseline::TRUNCATE_SQL)
  end
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

private def pd_draft(db, content = "{}")
  result = Facet::Domain::Draft.create(db, content, "system:test")
  result.should be_a(Facet::Domain::Draft::Result)
  result.as(Facet::Domain::Draft::Result).projection.id
end

private def pd_doctype(db, domain, doctype, fields)
  content = %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields}})
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{domain}.#{doctype}",
    content: content,
    meta: %({"parent_id": "#{domain}"}),
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")
end

private def pd_doc(db, domain, doctype, doc_id, content)
  Facet::Mutation::Client.create(
    db, domain, doctype,
    doc_id: doc_id,
    content: content,
    actioner_id: "system:test",
  )
  doc_id
end

private def pd_rows(db, domain, doctype) : Array(String)
  db.query_all(
    "SELECT id FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL ORDER BY id ASC",
    domain, doctype,
    as: String,
  )
end

private def pd_content(db, domain, doctype, doc_id) : JSON::Any
  Facet::Mutation::Client.fetch_projection(db, domain, doctype, doc_id).content
end

private def pd_publish(db, draft, target, *, documents : Facet::Domain::PublishDocuments::Selection? = nil, overwrite = false)
  Facet::Database.with_transaction do |txn|
    Facet::Domain::Publish.call(
      txn, draft, target,
      actioner_id: "user-1",
      overwrite: overwrite,
      documents: documents,
    )
  end
end

private def pd_selection(names : Array(String))
  Facet::Domain::PublishDocuments::Selection.new(names)
end

private def pd_definition(db, domain, doctype)
  Facet::Doctype::DefinitionStore.fetch(db, "#{domain}.#{doctype}")
    .as(Facet::Doctype::DoctypeDefinition)
end

private def pd_document_bytes(db, domain, doctype, ids) : Array(Int64)
  ids.map do |id|
    projection = Facet::Mutation::Client.fetch_projection(db, domain, doctype, id)
    Facet::Domain::Portable::BatchBudget.document_bytes(id, projection.content, projection.meta)
  end
end

private def pd_stream_batches(db, draft, definition, limits)
  batches = [] of Array(Facet::Domain::Portable::Archive::DocumentEntry)
  Facet::Domain::PublishDocuments.spec_stream_documents(db, draft, definition, limits) do |documents|
    batches << documents
  end
  batches
end

private def pd_expect_batches(db, domain, doctype, batches, expected_ids)
  batches.map { |batch| batch.map(&.id) }.should eq(expected_ids)
  documents = batches.flatten
  documents.map(&.id).should eq(expected_ids.flatten)
  documents.each do |document|
    projection = Facet::Mutation::Client.fetch_projection(db, domain, doctype, document.id)
    document.entry.content.should eq(projection.content)
    document.entry.meta.should eq(projection.meta)
  end
  documents
end

describe Facet::Domain::Publish do
  describe "document import", tags: "db" do
    it "carries selected, whole or no documents, handles batching and rolls back on error" do
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
        pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open"}))

        result = pd_publish(db, draft, "orders")
        result.should be_a(Facet::Domain::Publish::Result)
        result.as(Facet::Domain::Publish::Result).documents_imported.should eq(0)

        pd_rows(db, "orders", "Status").should be_empty
      end

      # carries the selected doctype's documents under the target name
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
        pd_doctype(db, draft, "Sample", %({"name": {"type": "string"}}))
        pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open"}))
        pd_doc(db, draft, "Status", "#{draft}.Status.2", %({"name": "closed"}))
        pd_doc(db, draft, "Sample", "#{draft}.Sample.1", %({"name": "fixture"}))

        result = pd_publish(db, draft, "orders", documents: pd_selection(["Status"]))
        result.should be_a(Facet::Domain::Publish::Result)
        result.as(Facet::Domain::Publish::Result).documents_imported.should eq(2)

        pd_rows(db, "orders", "Status").should eq(["orders.Status.1", "orders.Status.2"])
        pd_rows(db, "orders", "Sample").should be_empty
        pd_content(db, "orders", "Status", "orders.Status.1")["name"].as_s.should eq("open")
      end

      # carries every draft doctype when the selection names none
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
        pd_doctype(db, draft, "Sample", %({"name": {"type": "string"}}))
        pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open"}))
        pd_doc(db, draft, "Sample", "#{draft}.Sample.1", %({"name": "fixture"}))

        result = pd_publish(db, draft, "orders", documents: Facet::Domain::PublishDocuments::Selection.new)
        result.should be_a(Facet::Domain::Publish::Result)
        result.as(Facet::Domain::Publish::Result).documents_imported.should eq(2)

        pd_rows(db, "orders", "Status").size.should eq(1)
        pd_rows(db, "orders", "Sample").size.should eq(1)
      end

      # carries nothing when the selection is an empty list
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
        pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open"}))

        result = pd_publish(db, draft, "orders", documents: pd_selection([] of String))
        result.should be_a(Facet::Domain::Publish::Result)
        result.as(Facet::Domain::Publish::Result).documents_imported.should eq(0)
        pd_rows(db, "orders", "Status").should be_empty
      end

      # rewrites cross-doctype references from the draft identity to the target
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Category", %({"name": {"type": "string"}}))
        pd_doctype(db, draft, "Status",
          %({"name": {"type": "string"}, "category": {"type": "reference", "doctype": "#{draft}.Category"}}))
        pd_doc(db, draft, "Category", "#{draft}.Category.1", %({"name": "general"}))
        pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open", "category": "#{draft}.Category.1"}))

        result = pd_publish(db, draft, "orders", documents: pd_selection(["Category", "Status"]))
        result.should be_a(Facet::Domain::Publish::Result)

        pd_content(db, "orders", "Status", "orders.Status.1")["category"].as_s.should eq("orders.Category.1")
      end

      # orders the imported rows by the doctype's sort_order field
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status",
          %({"name": {"type": "string"}, "sort_order": {"type": "integer"}}))
        # Ids sort opposite to the intended display order, so id order alone
        # would invert the list.
        pd_doc(db, draft, "Status", "#{draft}.Status.a", %({"name": "third", "sort_order": 30}))
        pd_doc(db, draft, "Status", "#{draft}.Status.b", %({"name": "first", "sort_order": 10}))
        pd_doc(db, draft, "Status", "#{draft}.Status.c", %({"name": "second", "sort_order": 20}))

        result = pd_publish(db, draft, "orders", documents: pd_selection(["Status"]))
        result.should be_a(Facet::Domain::Publish::Result)

        names = db.query_all(
          "SELECT content->>'name' FROM projections WHERE domain = 'orders' AND doc_type = 'Status' " \
          "AND deleted_at IS NULL ORDER BY (content->>'sort_order')::int ASC",
          as: String,
        )
        names.should eq(["first", "second", "third"])
      end

      # decodes each row once in one-row id-order byte batches
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
        ids = %w[a b c d].map do |suffix|
          pd_doc(db, draft, "Status", "#{draft}.Status.#{suffix}", %({"name": "same"}))
        end

        # Domain, doctype, and deleted-row filters still apply to the cursor.
        deleted = pd_doc(db, draft, "Status", "#{draft}.Status.z", %({"name": "deleted"}))
        Facet::Mutation::Client.delete(db, draft, "Status", deleted, actioner_id: "system:test")
        pd_doctype(db, draft, "Sample", %({"name": {"type": "string"}}))
        pd_doc(db, draft, "Sample", "#{draft}.Sample.a", %({"name": "other doctype"}))
        other_draft = pd_draft(db)
        pd_doctype(db, other_draft, "Status", %({"name": {"type": "string"}}))
        pd_doc(db, other_draft, "Status", "#{other_draft}.Status.a", %({"name": "other domain"}))

        bytes = pd_document_bytes(db, draft, "Status", ids)
        bytes.uniq.size.should eq(1)
        limits = Facet::Domain::Portable::BatchBudget::Limits.new(10, bytes.first, bytes.first)
        definition = pd_definition(db, draft, "Status")

        Facet::Domain::PublishDocuments.reset_spec_row_decodes
        batches = pd_stream_batches(db, draft, definition, limits)

        documents = pd_expect_batches(db, draft, "Status", batches, ids.map { |id| [id] })
        documents.map { |document| Facet::Domain::Portable::BatchBudget.document_bytes(document) }.should eq(bytes)
        Facet::Domain::PublishDocuments.spec_row_decodes.should eq(ids.size)
      end

      # decodes each row once in one-row ordered byte batches with nulls last
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status",
          %({"name": {"type": "string"}, "sort_order": {"type": "integer"}}))
        fixtures = [
          {"a", 3000_i64},
          {"b", 1000_i64},
          {"c", 4000_i64},
          {"d", 2000_i64},
          {"e", nil},
          {"f", nil},
          {"g", 1000_i64},
        ] of Tuple(String, Int64?)
        ids = fixtures.map do |suffix, order|
          value = order.nil? ? "null" : order.to_s
          pd_doc(db, draft, "Status", "#{draft}.Status.#{suffix}",
            %({"name": "same", "sort_order": #{value}}))
        end
        deleted = pd_doc(db, draft, "Status", "#{draft}.Status.h",
          %({"name": "same", "sort_order": null}))
        Facet::Mutation::Client.delete(db, draft, "Status", deleted, actioner_id: "system:test")

        expected_ids = %w[b g d a c e f].map { |suffix| "#{draft}.Status.#{suffix}" }
        bytes = pd_document_bytes(db, draft, "Status", expected_ids)
        bytes.uniq.size.should eq(1)
        limits = Facet::Domain::Portable::BatchBudget::Limits.new(10, bytes.first, bytes.first)
        definition = pd_definition(db, draft, "Status")

        Facet::Domain::PublishDocuments.reset_spec_row_decodes
        batches = pd_stream_batches(db, draft, definition, limits)

        documents = pd_expect_batches(db, draft, "Status", batches, expected_ids.map { |id| [id] })
        documents.map { |document| Facet::Domain::Portable::BatchBudget.document_bytes(document) }.should eq(bytes)
        Facet::Domain::PublishDocuments.spec_row_decodes.should eq(ids.size)
      end

      # keeps row-cap batches and yields the final partial batch
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
        ids = %w[a b c d e].map do |suffix|
          pd_doc(db, draft, "Status", "#{draft}.Status.#{suffix}", %({"name": "same"}))
        end
        bytes = pd_document_bytes(db, draft, "Status", ids)
        byte_limit = bytes.sum + 1_i64
        limits = Facet::Domain::Portable::BatchBudget::Limits.new(2, byte_limit, byte_limit)
        definition = pd_definition(db, draft, "Status")

        Facet::Domain::PublishDocuments.reset_spec_row_decodes
        batches = pd_stream_batches(db, draft, definition, limits)

        pd_expect_batches(db, draft, "Status", batches, [ids[0, 2], ids[2, 2], ids[4, 1]])
        Facet::Domain::PublishDocuments.spec_row_decodes.should eq(ids.size)
      end

      # refuses a doctype the draft does not define
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))

        result = pd_publish(db, draft, "orders", documents: pd_selection(["Nope"]))
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should contain("Nope")
        err.message.should contain("not defined in draft")
      end

      # rolls the whole publish back when a document violates a unique constraint
      pd_reset_scenario
      with_db do |db|
        draft = pd_draft(db)
        pd_doctype(db, draft, "Status", %({"name": {"type": "string", "unique": true}}))
        pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open"}))
        pd_doc(db, draft, "Status", "#{draft}.Status.2", %({"name": "open"}))

        result = pd_publish(db, draft, "orders", documents: pd_selection(["Status"]))
        result.should be_a(Facet::ServiceError)

        # The transaction rolled back: neither the target nor the drop landed.
        db.query_one(
          "SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = 'orders' AND deleted_at IS NULL",
          as: Int64,
        ).should eq(0)
        pd_rows(db, draft, "Status").size.should eq(2)
      end
    end

    describe "overwrite publish" do
      it "imports new live doctypes on overwrite and refuses existing ones" do
        with_db do |db|
          Facet::Mutation::Client.create(
            db, "core", "Domain", doc_id: "orders",
            content: %({"description": "live"}),
            actioner_id: "system:test",
          )
          pd_doctype(db, "orders", "Order", %({"name": {"type": "string"}}))
          pd_doc(db, "orders", "Order", "orders.Order.1", %({"name": "live order"}))

          draft = pd_draft(db)
          pd_doctype(db, draft, "Order", %({"name": {"type": "string"}}))
          pd_doctype(db, draft, "Status", %({"name": {"type": "string"}}))
          pd_doc(db, draft, "Order", "#{draft}.Order.1", %({"name": "draft order"}))
          pd_doc(db, draft, "Status", "#{draft}.Status.1", %({"name": "open"}))

          result = pd_publish(db, draft, "orders", overwrite: true, documents: pd_selection(["Status"]))
          result.should be_a(Facet::Domain::Publish::Result)
          result.as(Facet::Domain::Publish::Result).documents_imported.should eq(1)

          pd_rows(db, "orders", "Status").should eq(["orders.Status.1"])
          # The live Order rows are untouched.
          pd_rows(db, "orders", "Order").should eq(["orders.Order.1"])
        end

        # refuses to import documents into a doctype the live target already defines
        pd_reset_scenario
        with_db do |db|
          Facet::Mutation::Client.create(
            db, "core", "Domain", doc_id: "orders",
            content: %({"description": "live"}),
            actioner_id: "system:test",
          )
          pd_doctype(db, "orders", "Order", %({"name": {"type": "string"}}))

          draft = pd_draft(db)
          pd_doctype(db, draft, "Order", %({"name": {"type": "string"}}))
          pd_doc(db, draft, "Order", "#{draft}.Order.9", %({"name": "draft order"}))

          result = pd_publish(db, draft, "orders", overwrite: true, documents: pd_selection(["Order"]))
          result.should be_a(Facet::ServiceError)
          err = result.as(Facet::ServiceError)
          err.status.should eq(422)
          err.message.should contain("already exists on the target")
          err.message.should contain("orders.Order")

          pd_rows(db, "orders", "Order").should be_empty
        end
      end
    end
  end

  describe ".parse_documents_field" do
    it "parses documents fields, whole-draft and named selections and rejects invalid shapes" do
      selection, error = Facet::Domain::Publish.parse_documents_field(nil)
      selection.should be_nil
      error.should be_nil

    # answers no selection when import is false
      selection, error = Facet::Domain::Publish.parse_documents_field(JSON.parse(%({"import": false})))
      selection.should be_nil
      error.should be_nil

    # answers a whole-draft selection when import is true and doctypes is absent
      selection, error = Facet::Domain::Publish.parse_documents_field(JSON.parse(%({"import": true})))
      error.should be_nil
      selection.should_not be_nil
      selection.as(Facet::Domain::PublishDocuments::Selection).doctypes.should be_nil

    # answers the named doctypes
      selection, error = Facet::Domain::Publish.parse_documents_field(
        JSON.parse(%({"import": true, "doctypes": ["Status", "Category"]})),
      )
      error.should be_nil
      selection.as(Facet::Domain::PublishDocuments::Selection).doctypes.should eq(["Status", "Category"])

    # rejects a non-object field
      _selection, error = Facet::Domain::Publish.parse_documents_field(JSON.parse(%("yes")))
      error.should_not be_nil
      error.as(Facet::ServiceError).status.should eq(422)

    # rejects a doctypes entry that is not a string
      _selection, error = Facet::Domain::Publish.parse_documents_field(
        JSON.parse(%({"import": true, "doctypes": [1]})),
      )
      error.should_not be_nil
      error.as(Facet::ServiceError).message.should contain("only strings")
    end
  end
end
