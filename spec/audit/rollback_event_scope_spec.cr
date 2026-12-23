# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/audit"
require "../../src/document"
require "../../src/event"
require "../../src/mutation/client"
require "../../src/rbac"

# Cluster rollback events must queue inside the cluster transaction and take
# its connection scope. When the cluster commits on a second connection while
# an outer transaction is active, a rollback of the outer transaction must
# keep the committed cluster's events.
describe "Audit::Rollback cluster event scope", tags: "db" do
  before_each do
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
  end

  after_each do
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
  end

  it "keeps cluster rollback events when an outer transaction on another connection rolls back" do
    Facet::Database.with_db(:read_only) do |outer_db|
      with_db do |cluster_db|
        domain = "revent#{unique_suffix(6)}"
        doctype = "ClusterEv"
        ensure_domain(cluster_db, domain)

        # A document born inside the cluster: its first mutation carries the
        # cluster trace, so the cluster undo re-tombstones it and enqueues one
        # `deleted` event.
        trace = Facet::Util::ScriptHelpers.ulid
        doc_id = Facet::Util::ScriptHelpers.ulid
        mutation_id = Facet::Mutation::Client.create(
          cluster_db, domain, doctype,
          doc_id: doc_id,
          content: %({"name": "born"}),
          actioner_id: "spec",
          cause: Facet::Mutation::Cause.new(
            kind: Facet::Mutation::CauseKind::Request,
            trace: trace,
          ),
        )

        # Drop the setup events.
        Facet::Event::Publisher.discard
        event_manager.clear!

        outer = Facet::Database.with_transaction(outer_db) do
          outcome = Facet::Audit::Rollback.call(
            cluster_db, mutation_id, Facet::RBAC::AuthContext.system,
            scope: Facet::Audit::Rollback::Scope::Cluster,
          )
          outcome.should be_a(Facet::Audit::Rollback::ClusterResult)
          Facet::ServiceError.new(422, "outer refused")
        end
        outer.should be_a(Facet::ServiceError)

        # The cluster transaction committed on cluster_db while outer_db
        # stayed open. The outer rollback must not discard its events.
        Facet::Event::Publisher.pending_count.should eq(1)
        Facet::Event::Publisher.flush

        events = event_manager.events_for("fanout:#{domain}.#{doctype}:#{doc_id}")
        events.size.should eq(1)
        events.first.headers["event"]?.try(&.as_s?).should eq("deleted")
      end
    end
  end
end
