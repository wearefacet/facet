# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/database"
require "../../src/event"
require "json"

# Events carry the scope of their transaction frame. A savepoint rollback
# discards only that scope and its nested scopes.
describe "Event::Publisher transaction scopes" do
  before_each do
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
  end

  after_each do
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
  end

  it "discards rolled-back savepoint events, nested scopes and top-level rollback events", tags: "db" do
    # discards only the rolled-back savepoint events when the outer frame swallows the failure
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

    # discards nested scope events on an exception and outer scope events on top-level rollback
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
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

    # keeps a second connection's committed events when a savepoint rolls back
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
    Facet::Database.with_db(:read_only) do |first|
      with_db do |second|
        result = Facet::Database.with_transaction(first) do |outer|
          Facet::Event::Publisher.enqueue("core", "DocType", "outer-kept", "created")

          inner = Facet::Database.with_transaction(outer) do |_savepoint|
            Facet::Event::Publisher.enqueue("core", "DocType", "savepoint-dropped", "created")
            Facet::Database.with_transaction(second) do
              Facet::Event::Publisher.enqueue("core", "DocType", "second-kept", "created")
            end
            Facet::ServiceError.new(422, "savepoint refused")
          end

          inner.should be_a(Facet::ServiceError)
          Facet::Event::Publisher.pending_count.should eq(2)
          :outer_ok
        end

        result.should eq(:outer_ok)
        Facet::Event::Publisher.flush
        event_manager.events_for("fanout:core.DocType:outer-kept").size.should eq(1)
        event_manager.events_for("fanout:core.DocType:second-kept").size.should eq(1)
        event_manager.events_for("fanout:core.DocType:savepoint-dropped").should be_empty
      end
    end

    # clears unscoped events on top-level rollback but keeps another connection's scope
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
    Facet::Database.with_db(:read_only) do |first|
      with_db do |second|
        Facet::Event::Publisher.enqueue("core", "DocType", "outside-dropped", "created")

        result = Facet::Database.with_transaction(first) do
          Facet::Database.with_transaction(second) do
            Facet::Event::Publisher.enqueue("core", "DocType", "second-kept", "created")
          end
          Facet::Event::Publisher.enqueue("core", "DocType", "txn-dropped", "created")
          Facet::ServiceError.new(422, "top refused")
        end

        result.should be_a(Facet::ServiceError)
        Facet::Event::Publisher.pending_count.should eq(1)
        Facet::Event::Publisher.flush
        event_manager.events_for("fanout:core.DocType:outside-dropped").should be_empty
        event_manager.events_for("fanout:core.DocType:txn-dropped").should be_empty
        event_manager.events_for("fanout:core.DocType:second-kept").size.should eq(1)
      end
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

  it "handles successful nested savepoints, released scopes, join frames and connection-tagged events", tags: "db" do
    # keeps nested successful savepoint events for the outer commit and flush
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

    # discards a released nested savepoint scope when the enclosing savepoint rolls back
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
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

    # does not open a scope frame for the ignore_if_set join path
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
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

    # tags an event with the writing connection scope when joined under another connection
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
    Facet::Database.with_db(:read_only) do |first|
      with_db do |second|
        result = Facet::Database.with_transaction(first) do |outer|
          Facet::Event::Publisher.enqueue(
            "core", "DocType", "outer-kept", "created",
            connection: outer,
          )

          inner = Facet::Database.with_transaction(second) do |second_txn|
            Facet::Event::Publisher.enqueue(
              "core", "DocType", "second-dropped", "created",
              connection: second_txn,
            )

            # The join opens no scope: the second connection stays on top
            # of the stack while the event belongs to the first connection.
            joined = Facet::Database.with_transaction(outer, ignore_if_set: true) do |txn|
              Facet::Event::Publisher.enqueue(
                "core", "DocType", "joined-kept", "created",
                connection: txn,
              )
              :joined_ok
            end
            joined.should eq(:joined_ok)

            Facet::ServiceError.new(422, "second refused")
          end
          inner.should be_a(Facet::ServiceError)

          # The second transaction rolled back its own scope. The event
          # tagged to the first connection stays pending.
          Facet::Event::Publisher.pending_count.should eq(2)
          :outer_ok
        end

        result.should eq(:outer_ok)
        Facet::Event::Publisher.flush
        event_manager.events_for("fanout:core.DocType:outer-kept").size.should eq(1)
        event_manager.events_for("fanout:core.DocType:joined-kept").size.should eq(1)
        event_manager.events_for("fanout:core.DocType:second-dropped").should be_empty
      end
    end
  end

  it "preserves connection-scoped events and flush timing across commits and rollbacks", tags: "db" do
    # keeps the first connection's event when a second connection rolls back at top level
    Facet::Database.with_db(:read_only) do |first|
      with_db do |second|
        result = Facet::Database.with_transaction(first) do |outer|
          Facet::Event::Publisher.enqueue(
            "core", "DocType", "first-kept", "created",
            connection: outer,
          )

          inner = Facet::Database.with_transaction(second) do |second_txn|
            Facet::Event::Publisher.enqueue(
              "core", "DocType", "second-dropped", "created",
              connection: second_txn,
            )
            Facet::ServiceError.new(422, "second refused")
          end
          inner.should be_a(Facet::ServiceError)
          Facet::Event::Publisher.pending_count.should eq(1)
          :outer_ok
        end

        result.should eq(:outer_ok)
        Facet::Event::Publisher.flush
        event_manager.events_for("fanout:core.DocType:first-kept").size.should eq(1)
        event_manager.events_for("fanout:core.DocType:second-dropped").should be_empty
      end
    end

    # keeps open-scope events queued when flush runs before commit
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
    with_db do |db|
      Facet::Database.with_transaction(db) do
        Facet::Event::Publisher.enqueue("core", "DocType", "before-commit", "created")
        Facet::Event::Publisher.flush
        Facet::Event::Publisher.pending_count.should eq(1)
        event_manager.events_for("fanout:core.DocType:before-commit").should be_empty
      end

      Facet::Event::Publisher.pending_count.should eq(1)
      Facet::Event::Publisher.flush
      Facet::Event::Publisher.pending_count.should eq(0)
      event_manager.events_for("fanout:core.DocType:before-commit").size.should eq(1)
    end

    # discards events flushed early when the transaction rolls back
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
    with_db do |db|
      result = Facet::Database.with_transaction(db) do
        Facet::Event::Publisher.enqueue("core", "DocType", "rolled-back", "created")
        Facet::Event::Publisher.flush
        Facet::ServiceError.new(422, "refused")
      end

      result.should be_a(Facet::ServiceError)
      Facet::Event::Publisher.pending_count.should eq(0)
      Facet::Event::Publisher.flush
      event_manager.events_for("fanout:core.DocType:rolled-back").should be_empty
    end

    # publishes committed events while an open scope stays queued
    Facet::Event::Publisher.discard
    Fiber.current.event_scope_stack = nil
    event_manager.clear!
    Facet::Database.with_db(:read_only) do |first|
      with_db do |second|
        Facet::Database.with_transaction(first) do |first_txn|
          Facet::Event::Publisher.enqueue("core", "DocType", "open-scope", "created", connection: first_txn)

          Facet::Database.with_transaction(second) do |second_txn|
            Facet::Event::Publisher.enqueue("core", "DocType", "closed-scope", "created", connection: second_txn)
          end

          Facet::Event::Publisher.flush
          event_manager.events_for("fanout:core.DocType:closed-scope").size.should eq(1)
          event_manager.events_for("fanout:core.DocType:open-scope").should be_empty
          Facet::Event::Publisher.pending_count.should eq(1)
        end

        Facet::Event::Publisher.flush
        event_manager.events_for("fanout:core.DocType:open-scope").size.should eq(1)
        Facet::Event::Publisher.pending_count.should eq(0)
      end
    end
  end
end
