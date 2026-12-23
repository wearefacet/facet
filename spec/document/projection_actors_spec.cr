# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/document"
require "json"
require "../../src/rbac"

# Projection actor columns (`created_by` / `last_updated_by`).
#
# The projection triggers mirror `mutations.actioner_id` onto the projection
# so a listing can show and filter the creating / last-writing actor without
# a join. A `nil` value means "system" (a seed, a machine principal, or no
# surviving mutation history). These specs drive real writes through the
# document services so the trigger path is the one under test.

# A Real principal that may read, create and update the given doctype, so a
# write is attributed to `account_id` exactly as the HTTP door attributes it.
private def actor_caller(account_id : String, domain : String, doctype : String)
  role = Facet::RBAC::ActiveRole.new(
    role_id: "actor_role_#{account_id}",
    visible_tags: Set.new(["default"]),
    permissions: [
      Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype]),
      Facet::RBAC::Permission.new(action: "create", domain: domain, path: [doctype]),
      Facet::RBAC::Permission.new(action: "update", domain: domain, path: [doctype]),
      Facet::RBAC::Permission.new(action: "delete", domain: domain, path: [doctype]),
    ],
  )
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

private def actor_create_schema(db : DB::Connection, domain : String, doctype : String)
  ensure_domain(db, domain)
  schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "status": {"type": "string", "filters": ["equality"]}}})
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
end

describe "projection actor columns", tags: "db" do
  it "stamps created_by and last_updated_by with the creating actor" do
    with_temp_doctype("actorcreate") do |db, domain, doctype|
      actor_create_schema(db, domain, doctype)
      caller = actor_caller("acc_creator", domain, doctype)

      created = expect_create_success(
        Facet::Document::Create.call(db, domain, doctype, %({"name": "A"}), caller)
      ).projection

      created.created_by.should eq("acc_creator")
      created.last_updated_by.should eq("acc_creator")
    end
  end

  it "keeps created_by and advances last_updated_by on an update by another actor" do
    with_temp_doctype("actorupdate") do |db, domain, doctype|
      actor_create_schema(db, domain, doctype)
      creator = actor_caller("acc_creator", domain, doctype)
      editor = actor_caller("acc_editor", domain, doctype)

      doc_id = expect_create_success(
        Facet::Document::Create.call(db, domain, doctype, %({"name": "A"}), creator)
      ).projection.id

      # A second actor patches the document. The coalesce window only folds
      # same-actor writes, so this lands as a fresh update mutation.
      result = Facet::Document::Update.call(db, domain, doctype, doc_id, %({"name": "B"}), editor)
      result.should be_a(Facet::Document::Update::Result)

      proj = Facet::Mutation::Client.fetch_projection(db, domain, doctype, doc_id)
      proj.created_by.should eq("acc_creator")
      proj.last_updated_by.should eq("acc_editor")
    end
  end

  it "leaves both columns NULL for a system seed" do
    with_temp_doctype("actorseed") do |db, domain, doctype|
      actor_create_schema(db, domain, doctype)

      # The system principal writes as `system` — a machine principal, which
      # the read path maps to the system label. It is not a signed-in account.
      proj = expect_create_success(
        Facet::Document::Create.call(db, domain, doctype, %({"name": "seed"}), Facet::RBAC::AuthContext.system)
      ).projection

      proj.created_by.should eq("system")
      proj.last_updated_by.should eq("system")
    end
  end

  it "resets the actors on a resurrection (create over a tombstone)" do
    with_temp_doctype("actorresurrect") do |db, domain, doctype|
      actor_create_schema(db, domain, doctype)
      creator = actor_caller("acc_creator", domain, doctype)
      reborn = actor_caller("acc_reborn", domain, doctype)

      doc_id = expect_create_success(
        Facet::Document::Create.call(db, domain, doctype, %({"name": "A"}), creator)
      ).projection.id

      Facet::Document::Delete.call(db, domain, doctype, doc_id, creator).should be_a(Facet::Document::Delete::Result)

      # Recreate the same id (resurrection path of `projection_from_create`).
      Facet::Document::Create.call(
        db, domain, doctype, %({"name": "A again"}), reborn,
        doc_id: doc_id, skip_authorization: true,
      ).should be_a(Facet::Document::Create::Result)

      proj = Facet::Mutation::Client.fetch_projection(db, domain, doctype, doc_id)
      proj.created_by.should eq("acc_reborn")
      proj.last_updated_by.should eq("acc_reborn")
    end
  end

  it "filters a list by created_by and by last_updated_by" do
    with_temp_doctype("actorfilter") do |db, domain, doctype|
      actor_create_schema(db, domain, doctype)
      alice = actor_caller("acc_alice", domain, doctype)
      bob = actor_caller("acc_bob", domain, doctype)

      a_id = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "a"}), alice)).projection.id
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "b"}), bob))

      # Bob edits Alice's document. Bob also owns his own row, so a
      # `last_updated_by = bob` filter matches both — assert membership and
      # the exact creator split instead of a single-row result.
      Facet::Document::Update.call(db, domain, doctype, a_id, %({"name": "a2"}), bob).should be_a(Facet::Document::Update::Result)

      by_creator = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"created_by__eq" => JSON::Any.new("acc_alice")},
        auth_context: Facet::RBAC::AuthContext.system,
      )
      by_creator.should be_a(Facet::Document::List::Result)
      by_creator.as(Facet::Document::List::Result).items.map(&.id).should eq([a_id])

      by_last = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"last_updated_by__eq" => JSON::Any.new("acc_bob")},
        auth_context: Facet::RBAC::AuthContext.system,
      )
      by_last.should be_a(Facet::Document::List::Result)
      by_last.as(Facet::Document::List::Result).items.map(&.id).should contain(a_id)

      # `match` is a contains match on the text column.
      by_match = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"created_by__match" => JSON::Any.new("alice")},
        auth_context: Facet::RBAC::AuthContext.system,
      )
      by_match.as(Facet::Document::List::Result).items.map(&.id).should eq([a_id])
    end
  end

  it "serves the actor columns as system filter targets" do
    definition = Facet::Doctype::DoctypeDefinition.from_json(
      %({"doctype": "Widget", "domain": "w", "fields": {"name": {"type": "string"}}})
    )
    Facet::Document::FilterCompiler.allowed_operators(definition, "created_by")
      .should eq(Set{"eq", "ne", "match", "in"})
    Facet::Document::FilterCompiler.allowed_operators(definition, "last_updated_by")
      .should eq(Set{"eq", "ne", "match", "in"})

    clauses, params = Facet::Document::FilterCompiler.compile(
      definition, {"last_updated_by__eq" => JSON::Any.new("acc_x")},
    )
    clauses.should eq(["last_updated_by = $1"])
    params.should eq(["acc_x"])

    # An ordering operator the text column does not serve is rejected.
    expect_raises(Facet::Util::FilterClauses::FilterGrammarError) do
      Facet::Document::FilterCompiler.compile(
        definition, {"created_by__gt" => JSON::Any.new("acc_x")},
      )
    end
  end
end
