# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# QB-07 — activating a grant queues the mirror-row backfill.
#
# `Replication::ActivationBackfill` finds the consumer doctypes that
# replicate from the producer and inserts one `replication_backfill` job
# per doctype. These examples drive the service directly (no worker): the
# job rows are the assertion, and the backfill itself is covered by
# `backfill_spec.cr`.
require "../spec_helper"
require "json"
require "../../src/replication"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"

# Registers a producer doctype plus one consumer doctype with a replicate
# field pointing at it. Returns the consumer doctype name.
def register_activation_pair(
  db,
  producer : String,
  consumer : String,
  source_doctype : String,
  consumer_doctype : String,
) : String
  ensure_domain(db, producer)
  ensure_domain(db, consumer)

  source_defn = %({
    "doctype": "#{source_doctype}",
    "domain": "#{producer}",
    "schema_version": 1,
    "aggregate_root": false,
    "display_name": "{{ name }}",
    "fields": {"name": {"type": "string", "required": true}}
  })
  res = Facet::Doctype::Create.call(db, "core", "DocType", source_defn, Facet::RBAC::AuthContext.system)
  raise "source doctype create failed: #{res.inspect}" unless res.is_a?(Facet::Doctype::Create::Result)

  consumer_defn = %({
    "doctype": "#{consumer_doctype}",
    "domain": "#{consumer}",
    "schema_version": 1,
    "aggregate_root": true,
    "display_name": "{{ label }}",
    "fields": {
      "label": {"type": "string", "required": true},
      "ref":   {"type": "reference", "doctype": "#{producer}.#{source_doctype}"},
      "ref_name": {
        "type": "string",
        "replicate": {"via": "ref", "field": "name"}
      }
    }
  })
  res2 = Facet::Doctype::Create.call(db, "core", "DocType", consumer_defn, Facet::RBAC::AuthContext.system)
  raise "consumer doctype create failed: #{res2.inspect}" unless res2.is_a?(Facet::Doctype::Create::Result)

  consumer_doctype
end

# The `replication_backfill` job rows for a doctype, newest first.
def activation_backfill_rows(db, domain : String, doc_type : String) : Array(String)
  db.query_all(
    "SELECT status FROM background_jobs WHERE kind = 'replication_backfill' " \
    "AND payload->>'domain' = $1 AND payload->>'doc_type' = $2",
    domain, doc_type, as: String)
end

describe "Replication::ActivationBackfill", tags: "db" do
  it "queues backfills once and skips non-replicating consumers" do
    # queues one backfill job for a consumer doctype replicating from the producer
    suffix = unique_suffix
    producer = "abp#{suffix}"
    consumer = "abc#{suffix}"
    source = "Person#{suffix.capitalize}"
    note = "Note#{suffix.capitalize}"

    with_db do |db|
      register_activation_pair(db, producer, consumer, source, note)

      ids = Facet::Replication::ActivationBackfill.enqueue(db, producer, consumer, "acc-1")
      ids.size.should eq(1)

      rows = activation_backfill_rows(db, consumer, note)
      rows.should eq(["pending"])
    end

    # skips a consumer doctype with no replicate field toward the producer
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    suffix = unique_suffix
    producer = "abp#{suffix}"
    consumer = "abc#{suffix}"

    with_db do |db|
      ensure_domain(db, producer)
      ensure_domain(db, consumer)
      defn = %({
        "doctype": "Plain#{suffix.capitalize}",
        "domain": "#{consumer}",
        "schema_version": 1,
        "aggregate_root": true,
        "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}}
      })
      res = Facet::Doctype::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)
      raise "doctype create failed: #{res.inspect}" unless res.is_a?(Facet::Doctype::Create::Result)

      Facet::Replication::ActivationBackfill.enqueue(db, producer, consumer, "acc-1").should be_empty
      activation_backfill_rows(db, consumer, "Plain#{suffix.capitalize}").should be_empty
    end

    # does not queue a second job while one is pending
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    suffix = unique_suffix
    producer = "abp#{suffix}"
    consumer = "abc#{suffix}"
    source = "Person#{suffix.capitalize}"
    note = "Note#{suffix.capitalize}"

    with_db do |db|
      register_activation_pair(db, producer, consumer, source, note)

      Facet::Replication::ActivationBackfill.enqueue(db, producer, consumer, "acc-1").size.should eq(1)
      Facet::Replication::ActivationBackfill.enqueue(db, producer, consumer, "acc-1").should be_empty
      activation_backfill_rows(db, consumer, note).size.should eq(1)
    end
  end
end
