# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/domain"
require "../../src/doctype"
require "../../src/document"

# Publish-time grant ticket filing (`Grants::PublishTickets.file`) — B-34.
#
# The scan files one ticket per live foreign producer domain reached from
# the consumer's replicate edges. The liveness predicate must treat a
# `core.Domain` document with an **absent `draft` key** as live: domains
# created through the direct path (`POST /Api/core/Domain`) carry no
# `draft` key, while draft-published producers carry `draft: false`.
# Both are live; only `draft: true` (and tombstones) exclude a producer.
#
# Coverage:
# 1. Direct-path producer (no `draft` key) — ticket files (the B-34 bug).
# 2. Draft-published producer (`draft: false`) — control, ticket files.
# 3. Producer still a draft — no ticket (draft producers surface as
#    `/check` diagnostics instead).
# 4. Producer tombstoned — no ticket.
# 5. Producer already holding two grants (one per other consumer) — the
#    third ticket still files (the B-44 bug: the grant lookup read one
#    row while the producer's subtree returns one grant per consumer).

# Persists a doctype definition under the given domain by writing directly
# to core.DocType. Works for draft (`_`-prefixed) and live domains alike.
private def spec_create_doctype(db : DB::Connection, domain : String, doctype : String, fields : String) : String
  content = %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "aggregate_root": true, "fields": #{fields}})
  doc_id = "#{domain}.#{doctype}"
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: doc_id,
    content: content,
    actioner_id: "system:test",
  )
  Facet::Doctype::DefinitionStore.invalidate(doc_id)
  doc_id
end

# Creates a live producer domain through the direct path (`POST
# /Api/core/Domain` → `Document::Create`) — the content carries no
# `draft` key.
private def spec_create_direct_domain(db : DB::Connection, name : String) : Nil
  result = Facet::Document::Create.call(
    db, "core", "Domain", %({"id": "#{name}", "name": "#{name}"}),
    Facet::RBAC::AuthContext.system,
  )
  result.should be_a(Facet::Document::Create::Result)
end

# Creates an empty draft and returns its name.
private def spec_create_draft(db : DB::Connection) : String
  result = Facet::Domain::Draft.create(db, "{}", "system:test")
  result.should be_a(Facet::Domain::Draft::Result)
  result.as(Facet::Domain::Draft::Result).projection.id
end

# Adds a replicate edge to the consumer draft and publishes it. Returns the
# publish result. `acceptance: true` pins the D11 verdict so the filed
# ticket lands active without a real RBAC principal.
private def spec_publish_consumer(db : DB::Connection, producer : String, producer_doctype : String, target : String, *, acceptance : Bool? = nil) : Facet::Domain::Publish::Result
  draft = spec_create_draft(db)
  spec_create_doctype(db, draft, "Haul", %({
    "ref": {"type": "reference", "doctype": "#{producer}.#{producer_doctype}", "required": true},
    "ref_name": {"type": "string", "replicate": {"via": "ref", "field": "name"}}
  }))
  result = Facet::Domain::Publish.call(db, draft, target, actioner_id: "system:test", publisher_holds_acceptance: acceptance)
  result.should be_a(Facet::Domain::Publish::Result)
  result.as(Facet::Domain::Publish::Result)
end

# Reads the grant document filed under the producer's subtree, or nil.
private def spec_fetch_grant(db : DB::Connection, producer : String) : JSON::Any?
  db.query_one?(
    "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
    "AND deleted_at IS NULL AND meta->>'parent_id' = $1",
    producer,
    as: JSON::Any,
  )
end

# Reads one grant under the producer admitting the given consumer, or nil.
def spec_fetch_grant_for(db : DB::Connection, producer : String, consumer : String) : JSON::Any?
  db.query_one?(
    "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
    "AND deleted_at IS NULL AND meta->>'parent_id' = $1 AND content->>'consumer_domain' = $2",
    producer, "core.Domain.#{consumer}",
    as: JSON::Any,
  )
end

# Seeds the consumer side of an activation fixture: a live domain whose
# doctype carries one replicate edge pulling `name` from
# producer.producer_doctype. Written straight to core.DocType — the
# activation scan reads the landed definitions, so no publish round-trip
# is needed.
def spec_seed_edge_consumer(db : DB::Connection, consumer : String, producer : String, producer_doctype : String) : Nil
  spec_create_direct_domain(db, consumer)
  spec_create_doctype(db, consumer, "Haul", %({
    "ref": {"type": "reference", "doctype": "#{producer}.#{producer_doctype}"},
    "ref_name": {"type": "string", "replicate": {"via": "ref", "field": "name"}}
  }))
end

# Writes one grant document straight into the producer's subtree (no
# validation pass — the fixture only needs the rows to exist). Unlike
# `upsert_grant` (spec/support/doctype_helper.cr) this accepts a producer
# that already holds grants — the shared helper assumes one grant per
# producer and reads the subtree with a single-row query.
private def spec_seed_grant(db : DB::Connection, producer : String, consumer : String) : Nil
  content = %({"consumer_domain": "core.Domain.#{consumer}", "resources": [{"doctype": "Thing", "tags": ["default"]}], "active": false})
  Facet::Mutation::Client.create(
    db, "core", "DomainGrant",
    doc_id: Facet::Util::ScriptHelpers.ulid,
    content: content,
    meta: %({"parent_id": #{producer.to_json}}),
    actioner_id: "system:test",
  )
end

module Facet
  module Grants
    describe PublishTickets, tags: "db" do
      it "files a ticket for a direct-path producer (no draft key)" do
        with_db do |db|
          producer = "dirprod-#{unique_suffix}"
          target = "depot-#{unique_suffix}"
          result = Facet::Database.with_transaction do |txn|
            spec_create_direct_domain(txn, producer)
            spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
            spec_publish_consumer(txn, producer, "Thing", target)
          end

          tickets = result.grant_tickets
          tickets.size.should eq(1)
          ticket = tickets.first
          ticket.producer.should eq(producer)
          ticket.filed.should be_true
          ticket.edges.size.should eq(1)
          ticket.edges.first.doctype.should eq("Thing")

          # The filed ticket is inert until accepted (system publisher).
          grant = spec_fetch_grant(db, producer)
          grant.should_not be_nil
          grant.not_nil!.as_h["active"].as_bool.should be_false
          grant.not_nil!.as_h["consumer_domain"].as_s.should eq("core.Domain.#{target}")
        end
      end

      it "queues the activation backfill when the publisher holds the acceptance right (D11)" do
        with_db do |db|
          producer = "accprod-#{unique_suffix}"
          target = "accdepot-#{unique_suffix}"
          result = Facet::Database.with_transaction do |txn|
            spec_create_direct_domain(txn, producer)
            spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
            spec_publish_consumer(txn, producer, "Thing", target, acceptance: true)
          end

          # The grant landed active, so the consumer's mirror rows are
          # queued for the backfill in the same publish transaction.
          result.grant_tickets.first.active.should be_true
          rows = db.query_all(
            "SELECT status FROM background_jobs WHERE kind = 'replication_backfill' " \
            "AND payload->>'domain' = $1 AND payload->>'doc_type' = 'Haul'",
            target, as: String)
          rows.should eq(["pending"])
        end
      end

      it "queues no activation backfill when the publisher files the grant inactive" do
        with_db do |db|
          producer = "fleetd-#{unique_suffix}"
          target = "depot-#{unique_suffix}"
          result = Facet::Database.with_transaction do |txn|
            producer_draft = spec_create_draft(txn)
            spec_create_doctype(txn, producer_draft, "Vehicle", %({"name": {"type": "string", "required": true}}))
            Facet::Domain::Publish.call(txn, producer_draft, producer, actioner_id: "system:test")
              .should be_a(Facet::Domain::Publish::Result)
            spec_publish_consumer(txn, producer, "Vehicle", target)
          end

          tickets = result.grant_tickets
          tickets.size.should eq(1)
          tickets.first.producer.should eq(producer)
          tickets.first.filed.should be_true
          tickets.first.active.should be_false
          spec_fetch_grant(db, producer).should_not be_nil

          # Inactive ticket: no backfill queued.
          db.query_one?(
            "SELECT 1 FROM background_jobs WHERE kind = 'replication_backfill' " \
            "AND payload->>'domain' = $1",
            target, as: Int32).should be_nil
        end
      end

      it "skips a producer that is still a draft" do
        with_db do |db|
          producer_draft = spec_create_draft(db)
          spec_create_doctype(db, producer_draft, "Thing", %({"name": {"type": "string"}}))

          target = "depot-#{unique_suffix}"
          result = spec_publish_consumer(db, producer_draft, "Thing", target)

          result.grant_tickets.size.should eq(0)
          spec_fetch_grant(db, producer_draft).should be_nil
        end
      end

      it "files a ticket when the producer already holds two grants (B-44)" do
        with_db do |db|
          producer = "multig-#{unique_suffix}"
          holder_a = "holda-#{unique_suffix}"
          holder_b = "holdb-#{unique_suffix}"
          target = "depot-#{unique_suffix}"

          result = Facet::Database.with_transaction do |txn|
            spec_create_direct_domain(txn, producer)
            spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
            spec_seed_grant(txn, producer, holder_a)
            spec_seed_grant(txn, producer, holder_b)
            spec_publish_consumer(txn, producer, "Thing", target)
          end

          tickets = result.grant_tickets
          tickets.size.should eq(1)
          tickets.first.producer.should eq(producer)
          tickets.first.filed.should be_true

          grant = spec_fetch_grant_for(db, producer, target)
          grant.should_not be_nil
          grant.not_nil!.as_h["active"].as_bool.should be_false
          grant.not_nil!.as_h["consumer_domain"].as_s.should eq("core.Domain.#{target}")
        end
      end

      it "skips a tombstoned producer" do
        with_db do |db|
          producer = "dirprod-#{unique_suffix}"
          spec_create_direct_domain(db, producer)
          spec_create_doctype(db, producer, "Thing", %({"name": {"type": "string"}}))
          dropped = Facet::Domain::Drop.call(db, producer, "system:test")
          dropped.should be_a(Facet::Domain::Drop::Result)

          target = "depot-#{unique_suffix}"
          result = spec_publish_consumer(db, producer, "Thing", target)

          result.grant_tickets.size.should eq(0)
          spec_fetch_grant(db, producer).should be_nil
        end
      end

      describe ".activate_dev_tickets" do
        # The activation write goes through `Document::Update.call`, which
        # needs the seeded `core.DomainGrant` doctype — bring the corpus
        # back after the per-example truncate.
        before_each do
          Facet::Database.with_db { |db| restore_seeded_baseline(db) }
        end

        it "activates the inactive ticket the consumer's edge names and queues the backfill" do
          with_db do |db|
            producer = "devprod-#{unique_suffix}"
            consumer = "devuse-#{unique_suffix}"
            Facet::Database.with_transaction do |txn|
              spec_create_direct_domain(txn, producer)
              spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
              spec_seed_edge_consumer(txn, consumer, producer, "Thing")
              spec_seed_grant(txn, producer, consumer)

              tickets = Facet::Grants::PublishTickets.activate_dev_tickets(txn, consumer, "system:test")
              tickets.size.should eq(1)
              ticket = tickets.first
              ticket.producer.should eq(producer)
              ticket.filed.should be_false
              ticket.active.should be_true
              ticket.dropped.should be_false
              ticket.edges.size.should eq(1)
              ticket.edges.first.doctype.should eq("Thing")
            end

            grant = spec_fetch_grant_for(db, producer, consumer)
            grant.not_nil!.as_h["active"].as_bool.should be_true

            # The activation queued the mirror-row backfill (QB-07), the
            # same call the manual activate route runs.
            rows = db.query_all(
              "SELECT status FROM background_jobs WHERE kind = 'replication_backfill' " \
              "AND payload->>'domain' = $1 AND payload->>'doc_type' = 'Haul'",
              consumer, as: String)
            rows.should eq(["pending"])
          end
        end

        it "is idempotent — an already active ticket writes nothing" do
          with_db do |db|
            producer = "idemprod-#{unique_suffix}"
            consumer = "idemuse-#{unique_suffix}"
            Facet::Database.with_transaction do |txn|
              spec_create_direct_domain(txn, producer)
              spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
              spec_seed_edge_consumer(txn, consumer, producer, "Thing")
              spec_seed_grant(txn, producer, consumer)

              Facet::Grants::PublishTickets.activate_dev_tickets(txn, consumer, "system:test")
              second = Facet::Grants::PublishTickets.activate_dev_tickets(txn, consumer, "system:test")
              second.should eq([] of Facet::Grants::PublishTickets::Ticket)
            end

            grant_id = db.query_one(
              "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
              "AND deleted_at IS NULL AND meta->>'parent_id' = $1 " \
              "AND content->>'consumer_domain' IN ($2, 'core.Domain.' || $2)",
              producer, consumer, as: String)
            updates = db.query_one(
              "SELECT count(*) FROM mutations WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
              "AND doc_id = $1 AND action = 'update'",
              grant_id, as: Int64)
            updates.should eq(1)
          end
        end

        it "leaves another consumer's inactive grant alone" do
          with_db do |db|
            producer = "isoprod-#{unique_suffix}"
            consumer = "isouse-#{unique_suffix}"
            other = "isoother-#{unique_suffix}"
            Facet::Database.with_transaction do |txn|
              spec_create_direct_domain(txn, producer)
              spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
              spec_seed_edge_consumer(txn, consumer, producer, "Thing")
              spec_seed_grant(txn, producer, consumer)
              spec_seed_grant(txn, producer, other)

              Facet::Grants::PublishTickets.activate_dev_tickets(txn, consumer, "system:test")
            end

            spec_fetch_grant_for(db, producer, consumer).not_nil!.as_h["active"].as_bool.should be_true
            spec_fetch_grant_for(db, producer, other).not_nil!.as_h["active"].as_bool.should be_false
          end
        end

        it "skips an edge whose producer is still a draft" do
          with_db do |db|
            producer_draft = spec_create_draft(db)
            spec_create_doctype(db, producer_draft, "Thing", %({"name": {"type": "string"}}))
            consumer = "draftuse-#{unique_suffix}"
            spec_seed_edge_consumer(db, consumer, producer_draft, "Thing")
            spec_seed_grant(db, producer_draft, consumer)

            tickets = Facet::Grants::PublishTickets.activate_dev_tickets(db, consumer, "system:test")
            tickets.size.should eq(0)
            spec_fetch_grant_for(db, producer_draft, consumer).not_nil!.as_h["active"].as_bool.should be_false
          end
        end

        it "activates nothing when the consumer declares no cross-domain edge" do
          with_db do |db|
            producer = "noedgeprod-#{unique_suffix}"
            consumer = "noedgeuse-#{unique_suffix}"
            Facet::Database.with_transaction do |txn|
              spec_create_direct_domain(txn, producer)
              spec_create_doctype(txn, producer, "Thing", %({"name": {"type": "string", "required": true}}))
              spec_create_direct_domain(txn, consumer)
              spec_create_doctype(txn, consumer, "Plain", %({"title": {"type": "string"}}))
              spec_seed_grant(txn, producer, consumer)

              tickets = Facet::Grants::PublishTickets.activate_dev_tickets(txn, consumer, "system:test")
              tickets.size.should eq(0)
            end

            spec_fetch_grant_for(db, producer, consumer).not_nil!.as_h["active"].as_bool.should be_false
          end
        end
      end
    end
  end
end
