# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/database"
require "../../src/event"
require "json"

# F19: savepoint rollback is scoped to the events of the rolled-back frame.
#
# Each `Database.with_transaction` frame that issues BEGIN or SAVEPOINT pushes
# an event scope. Events enqueued during that frame carry its scope. A savepoint
# rollback discards only the events of that scope and its nested scopes; the
# outer transaction keeps its events for its own commit and flush. A top-level
# rollback still discards the whole fiber queue.
describe "Event::Publisher scoped rollback" do
  before_each do
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
  end

  after_each do
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
  end

  it "discards only the rolled-back savepoint events when the outer frame swallows the failure" do
    with_db do |db|
      result = Facet::Database.with_transaction(db) do |txn|
        Facet::Event::Publisher.enqueue("core", "DocType", "outer-kept", "created")

        inner = Facet::Database.with_transaction(txn) do
          Facet::Event::Publisher.enqueue("core", "DocType", "inner-dropped", "created")
          Facet::ServiceError.new(422, "inner refused")
        end
        inner.should be_a(Facet::ServiceError)
        # The inner savepoint rolled back its own event immediately.
        Facet::Event::Publisher.pending_count.should eq(1)

        :outer_ok
      end

      result.should eq(:outer_ok)
      Facet::Event::Publisher.pending_count.should eq(1)

      Facet::Event::Publisher.flush
      Facet::Event::Publisher.pending_count.should eq(0)
      event_manager.events_for("fanout:core.DocType:outer-kept").size.should eq(1)
      event_manager.events_for("fanout:core.DocType:inner-dropped").should be_empty
    end
  end

  it "discards the nested scope events on an uncaught exception and all events on top-level rollback" do
    with_db do |db|
      expect_raises(Exception, "outer boom") do
        Facet::Database.with_transaction(db) do |txn|
          Facet::Event::Publisher.enqueue("core", "DocType", "outer-dropped", "created")

          begin
            Facet::Database.with_transaction(txn) do
              Facet::Event::Publisher.enqueue("core", "DocType", "inner-dropped", "created")
              raise "inner boom"
            end
          rescue ex : Exception
            ex.message.should eq("inner boom")
            # The inner savepoint discarded its own event; the outer event
            # is still pending before the outer frame re-raises.
            Facet::Event::Publisher.pending_count.should eq(1)
            raise "outer boom"
          end
        end
      end

      Facet::Event::Publisher.pending_count.should eq(0)
      Facet::Event::Publisher.flush
      event_manager.events_for("fanout:core.DocType:outer-dropped").should be_empty
      event_manager.events_for("fanout:core.DocType:inner-dropped").should be_empty
    end
  end

  it "discards the whole queue on the top-level rollback" do
    with_db do |db|
      # This event is enqueued outside any transaction; the top-level
      # rollback still discards the whole queue as before.
      Facet::Event::Publisher.enqueue("core", "DocType", "outside-dropped", "created")

      result = Facet::Database.with_transaction(db) do |_txn|
        Facet::Event::Publisher.enqueue("core", "DocType", "txn-dropped", "created")
        Facet::ServiceError.new(422, "top refused")
      end

      result.should be_a(Facet::ServiceError)
      Facet::Event::Publisher.pending_count.should eq(0)

      Facet::Event::Publisher.flush
      event_manager.events_for("fanout:core.DocType:outside-dropped").should be_empty
      event_manager.events_for("fanout:core.DocType:txn-dropped").should be_empty
    end
  end

  it "keeps events enqueued outside any transaction unchanged" do
    Facet::Event::Publisher.enqueue("hr", "Employee", "outside-1", "created")
    Facet::Event::Publisher.enqueue("hr", "Employee", "outside-2", "updated")
    Facet::Event::Publisher.pending_count.should eq(2)

    Facet::Event::Publisher.flush
    Facet::Event::Publisher.pending_count.should eq(0)
    event_manager.events_for("fanout:hr.Employee:outside-1").size.should eq(1)
    event_manager.events_for("fanout:hr.Employee:outside-2").size.should eq(1)
  end

  it "keeps nested successful savepoint events for the outer commit and flush" do
    with_db do |db|
      result = Facet::Database.with_transaction(db) do |txn|
        Facet::Event::Publisher.enqueue("core", "DocType", "outer-kept", "created")

        inner = Facet::Database.with_transaction(txn) do
          Facet::Event::Publisher.enqueue("core", "DocType", "inner-kept", "created")
          :inner_ok
        end
        inner.should eq(:inner_ok)
        Facet::Event::Publisher.pending_count.should eq(2)

        :outer_ok
      end

      result.should eq(:outer_ok)
      Facet::Event::Publisher.pending_count.should eq(2)

      Facet::Event::Publisher.flush
      Facet::Event::Publisher.pending_count.should eq(0)
      event_manager.events_for("fanout:core.DocType:outer-kept").size.should eq(1)
      event_manager.events_for("fanout:core.DocType:inner-kept").size.should eq(1)
    end
  end

  it "discards a released nested savepoint scope when the enclosing savepoint rolls back" do
    with_db do |db|
      result = Facet::Database.with_transaction(db) do |txn|
        Facet::Event::Publisher.enqueue("core", "DocType", "outer-kept", "created")

        middle = Facet::Database.with_transaction(txn) do
          Facet::Event::Publisher.enqueue("core", "DocType", "middle-dropped", "created")

          inner = Facet::Database.with_transaction(txn) do
            Facet::Event::Publisher.enqueue("core", "DocType", "inner-dropped", "created")
            :inner_ok
          end
          inner.should eq(:inner_ok)

          Facet::ServiceError.new(422, "middle refused")
        end
        middle.should be_a(Facet::ServiceError)
        Facet::Event::Publisher.pending_count.should eq(1)

        :outer_ok
      end

      result.should eq(:outer_ok)
      Facet::Event::Publisher.pending_count.should eq(1)

      Facet::Event::Publisher.flush
      event_manager.events_for("fanout:core.DocType:outer-kept").size.should eq(1)
      event_manager.events_for("fanout:core.DocType:middle-dropped").should be_empty
      event_manager.events_for("fanout:core.DocType:inner-dropped").should be_empty
    end
  end

  it "does not open a scope frame for the ignore_if_set join path" do
    with_db do |db|
      stack_size_in_join = 0
      result = Facet::Database.with_transaction(db) do |txn|
        Facet::Event::Publisher.enqueue("core", "DocType", "outer-kept", "created")

        joined = Facet::Database.with_transaction(txn, ignore_if_set: true) do
          stack_size_in_join = Fiber.current.event_scope_stack.try(&.size) || 0
          Facet::Event::Publisher.enqueue("core", "DocType", "joined-kept", "created")
          :joined_ok
        end
        joined.should eq(:joined_ok)

        :outer_ok
      end

      stack_size_in_join.should eq(1)
      result.should eq(:outer_ok)
      Facet::Event::Publisher.pending_count.should eq(2)

      Facet::Event::Publisher.flush
      event_manager.events_for("fanout:core.DocType:outer-kept").size.should eq(1)
      event_manager.events_for("fanout:core.DocType:joined-kept").size.should eq(1)
    end
  end
end
