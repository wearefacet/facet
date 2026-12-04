# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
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

  it "stamps the commit LSN on every flushed event" do
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!

    Fiber.current.commit_lsn = Facet::LSN.parse?("16/B374D848")
    Facet::Event::Publisher.enqueue("hr", "Employee", "e-1", "created")
    Facet::Event::Publisher.flush

    message = manager.events_for("FACET:RESOURCE:hr:Employee").first
    message.headers["lsn"]?.not_nil!.as_s.should eq("16/B374D848")
  end

  it "omits the lsn header when no commit token was captured" do
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!

    Facet::Event::Publisher.enqueue("hr", "Employee", "e-2", "created")
    Facet::Event::Publisher.flush

    message = manager.events_for("FACET:RESOURCE:hr:Employee").first
    message.headers.has_key?("lsn").should be_false
  end

  it "never publishes events buffered on a discarded (rolled-back) transaction" do
    manager = Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
    manager.clear!

    Fiber.current.commit_lsn = Facet::LSN.parse?("1/0")
    Facet::Event::Publisher.enqueue("hr", "Employee", "e-3", "created")
    Facet::Event::Publisher.discard # what a rollback does
    Fiber.current.commit_lsn = nil
    Facet::Event::Publisher.flush

    manager.events_for("FACET:RESOURCE:hr:Employee").should be_empty
  end
end
