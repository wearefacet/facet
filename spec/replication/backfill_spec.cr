# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Repair pass for replica fields whose source event was lost.
#
# `Replication::Backfill` re-pulls every replicate field of every live
# document of one consumer doctype. These examples drive the service
# directly (no Redis): the event bus is not involved, which is the point —
# the pass exists because the bus is at-most-once.
require "../spec_helper"
require "json"
require "../../src/replication"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"

# Registers a source doctype plus a consumer doctype with one replicate
# field. Same shape as the propagation spec's pair, kept local so this file
# depends on no Redis helper.
def register_backfill_pair(
  db,
  source_domain : String,
  source_doctype : String,
  consumer_domain : String,
  consumer_doctype : String,
  ref_field : String,
  replica_field : String,
  *,
  grant : Bool = false,
) : Nil
  ensure_domain(db, source_domain)
  ensure_domain(db, consumer_domain)

  if grant && source_domain != consumer_domain
    upsert_domain_with_grants(db, source_domain, %([
      {"to": "#{consumer_domain}", "doctype": "#{source_doctype}", "fields": ["name"]}
    ]))
  end

  source_defn = %({
    "doctype": "#{source_doctype}",
    "domain": "#{source_domain}",
    "schema_version": 1,
    "aggregate_root": false,
    "display_name": "{{ name }}",
    "fields": {
      "name": {"type": "string", "required": true}
    }
  })
  res = Facet::Doctype::Create.call(db, "core", "DocType", source_defn, Facet::RBAC::AuthContext.system)
  raise "source doctype create failed: #{res.inspect}" unless res.is_a?(Facet::Doctype::Create::Result)

  consumer_defn = %({
    "doctype": "#{consumer_doctype}",
    "domain": "#{consumer_domain}",
    "schema_version": 1,
    "aggregate_root": true,
    "display_name": "{{ label }}",
    "fields": {
      "label":   {"type": "string", "required": true},
      "#{ref_field}": {"type": "reference", "doctype": "#{source_domain}.#{source_doctype}"},
      "#{replica_field}": {
        "type": "string",
        "replicate": {"via": "#{ref_field}", "field": "name"}
      }
    }
  })
  res2 = Facet::Doctype::Create.call(db, "core", "DocType", consumer_defn, Facet::RBAC::AuthContext.system)
  raise "consumer doctype create failed: #{res2.inspect}" unless res2.is_a?(Facet::Doctype::Create::Result)
end

def create_backfill_source(db, source_domain : String, source_doctype : String, name : String) : String
  res = Facet::Document::Create.call(db, source_domain, source_doctype,
    %({"name": "#{name}"}),
    Facet::RBAC::AuthContext.system)
  raise "source create failed: #{res.inspect}" unless res.is_a?(Facet::Document::Create::Result)
  res.projection.id
end

# Creates a consumer with no `via` value — the backfill must count it as
# skipped, never fail on it.
def create_backfill_consumer_without_via(db, consumer_domain : String, consumer_doctype : String) : String
  res = Facet::Document::Create.call(db, consumer_domain, consumer_doctype,
    %({"label": "orphan"}),
    Facet::RBAC::AuthContext.system)
  raise "consumer create failed: #{res.inspect}" unless res.is_a?(Facet::Document::Create::Result)
  res.projection.id
end

def backfill_replica(db, consumer_domain : String, consumer_doctype : String, consumer_id : String, replica_field : String) : JSON::Any?
  Facet::Mutation::Client.fetch_content(db, consumer_domain, consumer_doctype, consumer_id)
    .as_h[replica_field]?
end

# Makes the replica stale without going through the event bus: the source
# is renamed and the consumer is left untouched — exactly the lost-event
# state the backfill repairs.
def desync_replica(db, consumer_domain : String, consumer_doctype : String, consumer_id : String, replica_field : String, stale : String) : Nil
  Facet::Database.with_transaction(db) do |txn|
    content = Facet::Mutation::Client.fetch_content(txn, consumer_domain, consumer_doctype, consumer_id).as_h
    content[replica_field] = JSON::Any.new(stale)
    Facet::Mutation::Client.create(
      txn, consumer_domain, consumer_doctype,
      doc_id: consumer_id,
      content: JSON::Any.new(content).to_json,
      actioner_id: "system:test",
    )
  end
end

describe "Replication::Backfill", tags: "db" do
  it "repairs a stale replica from the current source value" do
    suffix = unique_suffix
    source_domain = "bf#{suffix}"
    source_doctype = "Person#{suffix.capitalize}"
    consumer_domain = "bfc#{suffix}"
    consumer_doctype = "Note#{suffix.capitalize}"

    with_db do |db|
      register_backfill_pair(db, source_domain, source_doctype, consumer_domain,
        consumer_doctype, "person", "person_name", grant: true)

      source_id = create_backfill_source(db, source_domain, source_doctype, "Alice")
      via = "#{source_domain}.#{source_doctype}.#{source_id}"
      consumer = Facet::Document::Create.call(db, consumer_domain, consumer_doctype,
        %({"label": "c1", "person": "#{via}"}),
        Facet::RBAC::AuthContext.system)
      raise "consumer create failed: #{consumer.inspect}" unless consumer.is_a?(Facet::Document::Create::Result)
      consumer_id = consumer.projection.id

      # Simulate the lost event: source renamed, consumer replica frozen.
      Facet::Document::Update.call(db, source_domain, source_doctype, source_id,
        %({"name": "Alice Renamed"}),
        Facet::RBAC::AuthContext.system)
      desync_replica(db, consumer_domain, consumer_doctype, consumer_id, "person_name", "Alice")

      backfill_replica(db, consumer_domain, consumer_doctype, consumer_id, "person_name")
        .should eq(JSON::Any.new("Alice"))

      result = Facet::Replication::Backfill.call(db, consumer_domain, consumer_doctype) { |_r| }
      result.should be_a(Facet::Replication::Backfill::Result)
      stats = result.as(Facet::Replication::Backfill::Result).stats

      stats.changed.get.should eq(1)
      stats.failed.get.should eq(0)
      backfill_replica(db, consumer_domain, consumer_doctype, consumer_id, "person_name")
        .should eq(JSON::Any.new("Alice Renamed"))
    end
  end

  it "leaves an in-sync replica untouched and writes no mutation" do
    suffix = unique_suffix
    source_domain = "bf#{suffix}"
    source_doctype = "Person#{suffix.capitalize}"
    consumer_domain = "bfc#{suffix}"
    consumer_doctype = "Note#{suffix.capitalize}"

    with_db do |db|
      register_backfill_pair(db, source_domain, source_doctype, consumer_domain,
        consumer_doctype, "person", "person_name", grant: true)

      source_id = create_backfill_source(db, source_domain, source_doctype, "Bob")
      via = "#{source_domain}.#{source_doctype}.#{source_id}"
      consumer = Facet::Document::Create.call(db, consumer_domain, consumer_doctype,
        %({"label": "c1", "person": "#{via}"}),
        Facet::RBAC::AuthContext.system)
      raise "consumer create failed: #{consumer.inspect}" unless consumer.is_a?(Facet::Document::Create::Result)
      consumer_id = consumer.projection.id

      # Create-pull already filled the replica.
      backfill_replica(db, consumer_domain, consumer_doctype, consumer_id, "person_name")
        .should eq(JSON::Any.new("Bob"))

      result = Facet::Replication::Backfill.call(db, consumer_domain, consumer_doctype) { |_r| }
      stats = result.as(Facet::Replication::Backfill::Result).stats

      stats.changed.get.should eq(0)
      stats.unchanged.get.should eq(1)
    end
  end

  it "counts a consumer with no via value as skipped, not failed" do
    suffix = unique_suffix
    source_domain = "bf#{suffix}"
    source_doctype = "Person#{suffix.capitalize}"
    consumer_domain = "bfc#{suffix}"
    consumer_doctype = "Note#{suffix.capitalize}"

    with_db do |db|
      register_backfill_pair(db, source_domain, source_doctype, consumer_domain,
        consumer_doctype, "person", "person_name", grant: true)

      create_backfill_consumer_without_via(db, consumer_domain, consumer_doctype)

      result = Facet::Replication::Backfill.call(db, consumer_domain, consumer_doctype) { |_r| }
      stats = result.as(Facet::Replication::Backfill::Result).stats

      stats.skipped_no_via.get.should eq(1)
      stats.failed.get.should eq(0)
    end
  end

  it "skips the field when no active grant covers the source (fail closed)" do
    suffix = unique_suffix
    source_domain = "bf#{suffix}"
    source_doctype = "Person#{suffix.capitalize}"
    consumer_domain = "bfc#{suffix}"
    consumer_doctype = "Note#{suffix.capitalize}"

    with_db do |db|
      register_backfill_pair(db, source_domain, source_doctype, consumer_domain,
        consumer_doctype, "person", "person_name", grant: false)

      create_backfill_source(db, source_domain, source_doctype, "Carol")

      result = Facet::Replication::Backfill.call(db, consumer_domain, consumer_doctype) { |_r| }
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(422)
    end
  end

  it "refuses a doctype that declares no replicate field" do
    suffix = unique_suffix
    domain = "bfp#{suffix}"
    doctype = "Plain#{suffix.capitalize}"

    with_db do |db|
      ensure_domain(db, domain)
      defn = %({
        "doctype": "#{doctype}",
        "domain": "#{domain}",
        "schema_version": 1,
        "aggregate_root": true,
        "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}}
      })
      res = Facet::Doctype::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system)
      raise "doctype create failed: #{res.inspect}" unless res.is_a?(Facet::Doctype::Create::Result)

      result = Facet::Replication::Backfill.call(db, domain, doctype) { |_r| }
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(422)
    end
  end
end
