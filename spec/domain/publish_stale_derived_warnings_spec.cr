# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/domain"
require "../../src/doctype"
require "../../src/mutation/json_diff"

# STALE-LABEL-01: an overwrite publish that changes a `display_name` or
# `search` template leaves every live row's derived column stale until a
# re-project. The publish response must warn and point at the CLI.

# ── Helpers ─────────────────────────────────────────────────────────────────

# Writes one `Widget` definition under `domain`. `display_name` / `search`
# are omitted from the content when nil — an absent template is no template.
private def write_widget_definition(db, domain, display_name, search)
  content = JSON.build do |j|
    j.object do
      j.field "doctype", "Widget"
      j.field "domain", domain
      j.field "schema_version", 1
      j.field "fields", JSON.parse(%({"name": {"type": "string"}}))
      j.field "display_name", display_name if display_name
      j.field "search", search if search
    end
  end
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{domain}.Widget",
    content: content,
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate("#{domain}.Widget")
end

# Replaces the draft's `Widget` definition with the caller's templates.
private def rewrite_draft_widget_definition(db, draft, display_name, search)
  content = JSON.build do |j|
    j.object do
      j.field "doctype", "Widget"
      j.field "domain", draft
      j.field "schema_version", 1
      j.field "fields", JSON.parse(%({"name": {"type": "string"}}))
      j.field "display_name", display_name if display_name
      j.field "search", search if search
    end
  end
  Facet::Mutation::Client.update(
    db, "core", "DocType", "#{draft}.Widget",
    diff_json: Facet::Mutation::JsonDiff.diff(
      Facet::Mutation::Client.fetch_content(db, "core", "DocType", "#{draft}.Widget"),
      JSON.parse(content),
    ).to_json,
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate("#{draft}.Widget")
end

# Creates the live `orders` domain with one `Widget` doctype carrying the
# caller's templates, then forks a draft from it. `with_document` adds one
# live row — the stale-column case needs a row to be stale.
private def seed_orders_and_draft(db, display_name = nil, search = nil, with_document = true)
  ensure_domain(db, "orders")
  write_widget_definition(db, "orders", display_name, search)
  if with_document
    Facet::Mutation::Client.create(
      db, "orders", "Widget",
      doc_id: Facet::Util::ScriptHelpers.ulid,
      content: %({"name": "alice"}),
      actioner_id: "system:test",
    )
  end

  draft_result = Facet::Domain::Draft.create_from(db, "orders", "user-1")
  draft_result.should be_a(Facet::Domain::Draft::Result)
  draft_result.as(Facet::Domain::Draft::Result).projection.id
end

private def publish_over_orders(db, draft)
  Facet::Database.with_transaction do |txn|
    Facet::Domain::Publish.call(txn, draft, "orders", actioner_id: "user-1", overwrite: true)
  end
end

module Facet::Domain
  describe Publish do
    describe "stale derived-column warnings (STALE-LABEL-01)", tags: "db" do
      it "warns when the display_name template changed and live rows exist" do
        with_db do |db|
          draft = seed_orders_and_draft(db, display_name: "{{ name }}")
          rewrite_draft_widget_definition(db, draft, "Widget {{ name }}", nil)

          result = publish_over_orders(db, draft)
          result.should be_a(Publish::Result)
          warnings = result.as(Publish::Result).warnings

          warnings.size.should eq(1)
          warnings.first.should contain("display_name")
          warnings.first.should contain("'orders.Widget'")
          warnings.first.should contain("1 live document")
          warnings.first.should contain("facet doctype:reproject orders.Widget")
        end
      end

      it "warns when the search template changed and live rows exist" do
        with_db do |db|
          draft = seed_orders_and_draft(db, display_name: "{{ name }}", search: "{{ name }}")
          rewrite_draft_widget_definition(db, draft, "{{ name }}", "{{ name }} alice")

          result = publish_over_orders(db, draft)
          result.should be_a(Publish::Result)
          warnings = result.as(Publish::Result).warnings

          warnings.size.should eq(1)
          warnings.first.should contain("search")
          warnings.first.should contain("facet doctype:reproject orders.Widget")
        end
      end

      it "does not warn when both templates are unchanged" do
        with_db do |db|
          draft = seed_orders_and_draft(db, display_name: "{{ name }}", search: "{{ name }}")

          result = publish_over_orders(db, draft)
          result.should be_a(Publish::Result)
          result.as(Publish::Result).warnings.should be_empty
        end
      end

      it "does not warn when the doctype has no live rows" do
        with_db do |db|
          draft = seed_orders_and_draft(db, display_name: "{{ name }}", with_document: false)
          rewrite_draft_widget_definition(db, draft, "Widget {{ name }}", nil)

          result = publish_over_orders(db, draft)
          result.should be_a(Publish::Result)
          result.as(Publish::Result).warnings.should be_empty
        end
      end

      it "does not warn on a fresh publish" do
        with_db do |db|
          draft_result = Facet::Domain::Draft.create(db, "{}", "system:test")
          draft_result.should be_a(Facet::Domain::Draft::Result)
          draft = draft_result.as(Facet::Domain::Draft::Result).projection.id
          write_widget_definition(db, draft, "Widget {{ name }}", nil)

          result = Facet::Database.with_transaction do |txn|
            Facet::Domain::Publish.call(txn, draft, "freshorders", actioner_id: "user-1")
          end
          result.should be_a(Publish::Result)
          result.as(Publish::Result).warnings.should be_empty
        end
      end
    end
  end
end
