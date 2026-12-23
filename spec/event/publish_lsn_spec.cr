# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/database"
require "../../src/event/publisher"
require "../../src/event/in_process_manager"

# The `lsn` stamp on flushed events (doc/backend/read-replica.md). The commit
# token lives on the fiber; `flush` copies it into each event's headers so a
# consumer can read on a replica only once it has replayed that commit.
describe "Event::Publisher LSN stamping" do
  before_each do
    Facet::Event::Publisher.discard
    Fiber.current.commit_lsn = nil
  end

  after_each do
    Fiber.current.commit_lsn = nil
    Facet::Event::Publisher.discard
  end

  it "stamps, omits and discards the commit LSN on flushed events" do
    # stamps the commit LSN on every flushed event
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!

    Fiber.current.commit_lsn = Facet::LSN.parse?("16/B374D848")
    Facet::Event::Publisher.enqueue("hr", "Employee", "e-1", "created")
    Facet::Event::Publisher.flush

    message = manager.events_for("FACET:RESOURCE:hr:Employee").first
    message.headers["lsn"]?.not_nil!.as_s.should eq("16/B374D848")

    # omits the lsn header when no commit token was captured
    Fiber.current.commit_lsn = nil
    Facet::Event::Publisher.discard
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!

    Facet::Event::Publisher.enqueue("hr", "Employee", "e-2", "created")
    Facet::Event::Publisher.flush

    message = manager.events_for("FACET:RESOURCE:hr:Employee").first
    message.headers.has_key?("lsn").should be_false

    # never publishes events buffered on a discarded (rolled-back) transaction
    Fiber.current.commit_lsn = nil
    Facet::Event::Publisher.discard
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!

    Fiber.current.commit_lsn = Facet::LSN.parse?("1/0")
    Facet::Event::Publisher.enqueue("hr", "Employee", "e-3", "created")
    Facet::Event::Publisher.discard # what a rollback does
    Fiber.current.commit_lsn = nil
    Facet::Event::Publisher.flush

    manager.events_for("FACET:RESOURCE:hr:Employee").should be_empty
  end

  it "keeps the scoped commit LSN on flush and across rollback", tags: "db" do
    # uses the event's own transaction scope commit LSN over the fiber token
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!
    Fiber.current.event_scope_stack = nil

    with_db do |db|
      scope = Facet::Event::Publisher.push_scope(db)
      scope.commit_lsn = Facet::LSN.parse?("16/AAAA")
      scope.mark_committed!
      Fiber.current.commit_lsn = Facet::LSN.parse?("16/BBBB")
      Facet::Event::Publisher.enqueue(
        "hr", "Employee", "scoped-1", "created", connection: db)
      Facet::Event::Publisher.pop_scope(db)
    end
    Facet::Event::Publisher.flush

    message = manager.events_for("FACET:RESOURCE:hr:Employee").first
    message.headers["lsn"]?.not_nil!.as_s.should eq("16/AAAA")

    # keeps the previous commit token when a transaction rolls back
    Fiber.current.event_scope_stack = nil
    Fiber.current.commit_lsn = nil
    Facet::Event::Publisher.discard
    with_db do |db|
      # A fresh rw checkout clears the token; set it after checkout, as a
      # prior committed transaction on this fiber would have.
      Fiber.current.commit_lsn = Facet::LSN.parse?("16/CCCC")
      result = Facet::Database.with_transaction(db) do
        Facet::ServiceError.new(422, "rollback")
      end
      result.should be_a(Facet::ServiceError)
      Fiber.current.commit_lsn.not_nil!.to_s.should eq("16/CCCC")
    end
  end

end
