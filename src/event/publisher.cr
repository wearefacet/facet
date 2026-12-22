# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../event"
require "../doctype/definition_store"
require "./scope"

module Facet
  module Event
    # Fiber-local event enqueue that flushes after the DB transaction commits.
    #
    # Services call `Event::Publisher.enqueue(...)` during mutation processing.
    # The HTTP layer calls `Event::Publisher.flush` after the DB transaction
    # commits (but before the HTTP response is written). Each transaction
    # frame tags the events it enqueues. Savepoint rollback discards only its
    # own scope. Top-level rollback also clears unscoped events, as before.
    #
    # ## Manager requirement
    #
    # A manager **must** be set at startup (via `Publisher.manager=`). Without it
    # `enqueue` buffers events but `flush` raises a hard error.
    #
    # In production the manager is an `Event::Manager` backed by Redis.
    # In tests or single-process setups, use `Event::InProcessManager` to
    # keep events in memory without a Redis connection.
    module Publisher
      # The event manager instance. Must respond to `publish_resource_event`.
      # Set to an `Event::Manager` instance in production (from main.cr) or
      # an `Event::InProcessManager` in tests / single-process dev.
      class_getter manager : Manager | InProcessManager? = nil

      # A single pending event.
      #
      # `cause` carries the mutation's audit cause (`Mutation::Cause` —
      # kind/name/event/source/parent/trace). It mirrors the
      # `mutations.meta.cause` JSON so event consumers (hooks, replication,
      # webhooks) can link their own writes to the source mutation and
      # inherit its causal trace without parsing string conventions.
      #
      # `reentrant` marks events emitted by a replication-driven mutation.
      # Downstream replication handlers inspect the `reentrant` header and
      # skip — this is the one-hop guarantee that prevents A→B→C chains from
      # propagating transitively.
      # `payload` overrides the default `{"id": doc_id}` content. Events
      # that carry more than a document id (e.g. the `notified` event) use
      # it. `fanout_channels` overrides the derived document fanout channel
      # (`fanout:{domain}.{doc_type}:{doc_id}`); `nil` keeps the default,
      # an explicit list replaces it — the `notified` event uses this to
      # publish only to the recipient's own channel.
      #
      # `cause` carries a pre-serialized cause object (the common path).
      # `cause_struct` carries the cause as a `Mutation::Cause` value that
      # serializes only at flush time. Bulk writers (the import loop) use
      # `cause_struct` so a large buffered batch does not hold one parsed
      # `JSON::Any` tree per row until the single post-commit flush — the
      # struct is a handful of small string refs, serialized once per event
      # in `publish_pending`. At most one of the two is set.
      record PendingEvent,
        domain : String,
        doc_type : String,
        doc_id : String,
        event : String,
        mutation_id : String? = nil,
        actioner_id : String = "system",
        cause : ::JSON::Any? = nil,
        reentrant : Bool = false,
        payload : Hash(String, ::JSON::Any)? = nil,
        fanout_channels : Array(String)? = nil,
        cause_struct : Mutation::Cause? = nil,
        scope : Scope? = nil

      # ── Configuration ────────────────────────────────────────────────────────

      # Set the manager reference at startup (from main.cr or spec_helper).
      def self.manager=(mgr : Manager | InProcessManager?) : Nil
        @@manager = mgr
      end

      # Installs a config-built manager when the process has none. CLI
      # commands have no boot-time manager (only `run_server` sets one), but
      # their mutations buffer events that must publish — `CLI.dispatch`
      # calls this before flushing. An existing manager survives: the spec
      # suite's `InProcessManager` is never replaced. Construction does not
      # connect — the Redis client opens on first publish — so a command
      # that buffers nothing never touches Redis.
      def self.ensure_config_manager : Nil
        @@manager ||= Manager.new(
          config: Facet::Config.instance.event,
          service_id: Facet::Service.service_id("facet-cli"),
        )
      end

      # ── Enqueue ────────────────────────────────────────────────────────────

      # Enqueue a resource event for publication after the current DB
      # transaction commits. Uses fiber-local storage so concurrent requests
      # on different fibers do not interfere.
      #
      # `connection` selects the transaction scope that tags the event: the
      # event takes the innermost scope of that connection. A connection with
      # no active scope gives an unscoped event; the scope of another
      # connection is never used. When `connection` is nil, the event takes
      # the top scope of the stack.
      def self.enqueue(
        domain : String,
        doc_type : String,
        doc_id : String,
        event : String,
        mutation_id : String? = nil,
        actioner_id : String = "system",
        cause : ::JSON::Any? = nil,
        reentrant : Bool = false,
        payload : Hash(String, ::JSON::Any)? = nil,
        fanout_channels : Array(String)? = nil,
        cause_struct : Mutation::Cause? = nil,
        connection : DB::Connection? = nil,
      ) : Nil
        queue = Fiber.current.event_publish_queue ||= [] of PendingEvent
        queue << PendingEvent.new(
          domain: domain,
          doc_type: doc_type,
          doc_id: doc_id,
          event: event,
          mutation_id: mutation_id,
          actioner_id: actioner_id,
          cause: cause,
          reentrant: reentrant,
          payload: payload,
          fanout_channels: fanout_channels,
          cause_struct: cause_struct,
          scope: current_scope(connection),
        )
      end

      # ── Transaction scopes ──────────────────────────────────────────────────

      # The innermost active scope in dynamic call order, or nil when the
      # fiber is outside every transaction. When `connection` is set, only
      # scopes on that connection are eligible; a connection with no active
      # scope returns nil.
      def self.current_scope(connection : DB::Connection? = nil) : Scope?
        stack = Fiber.current.event_scope_stack
        return nil unless stack
        return stack.last? if connection.nil?
        stack.reverse_each do |candidate|
          return candidate if candidate.connection.same?(connection)
        end
        nil
      end

      # Counts one mutation on the writing connection's active scope. Falls
      # back to the fiber counters when no scope exists (a bare statement
      # outside `Database.with_transaction`).
      def self.note_mutation(db : DB::Connection, *, limiter : Bool) : Nil
        if scope = current_scope(db)
          scope.note_mutation(limiter: limiter)
        else
          Fiber.current.mutation_count += 1 if limiter
          Fiber.current.lsn_mutation_count += 1
        end
      end

      # Registers a callback that runs after the outermost commit of the
      # current transaction on `db`. A savepoint rollback discards it. Runs
      # immediately when no transaction is active on `db`.
      def self.add_after_commit(db : DB::Connection, &block : -> Nil) : Nil
        if scope = current_scope(db)
          scope.add_after_commit { block.call }
        else
          block.call
        end
      end

      # Registers a callback that runs when the outermost transaction on `db`
      # ends, after COMMIT or after ROLLBACK. Runs immediately when no
      # transaction is active on `db`.
      def self.add_after_finish(db : DB::Connection, &block : -> Nil) : Nil
        if scope = current_scope(db)
          scope.root.add_after_finish { block.call }
        else
          block.call
        end
      end

      # Runs the committed frame's after-commit callbacks in registration
      # order. A failing callback is logged and never fails the commit.
      def self.run_after_commit(scope : Scope) : Nil
        scope.after_commit_callbacks.each { |callback| run_scope_callback(callback) }
      end

      # Runs the frame's end-of-transaction callbacks after COMMIT or rollback.
      def self.run_after_finish(scope : Scope) : Nil
        scope.after_finish_callbacks.each { |callback| run_scope_callback(callback) }
      end

      private def self.run_scope_callback(callback : Proc(Nil)) : Nil
        callback.call
      rescue ex
        Log.error(exception: ex) do
          "Transaction callback failed: #{ex.class}: #{ex.message || "(no message)"}"
        end
      end

      # Pushes a transaction scope for `db`. The parent is the active scope
      # on the same connection, not a scope on another connection.
      def self.push_scope(db : DB::Connection) : Scope
        stack = Fiber.current.event_scope_stack ||= [] of Scope
        parent : Scope? = nil
        stack.reverse_each do |candidate|
          if candidate.connection.same?(db)
            parent = candidate
            break
          end
        end
        scope = Scope.new(parent, db)
        stack << scope
        scope
      end

      # Pops the innermost scope for `db`. Events keep their scope tag, so a
      # committed child scope stays attributed to its parent frame.
      def self.pop_scope(db : DB::Connection) : Scope?
        stack = Fiber.current.event_scope_stack
        return nil unless stack
        index = stack.rindex(&.connection.same?(db))
        return nil unless index
        popped = stack.delete_at(index)
        Fiber.current.event_scope_stack = nil if stack.empty?
        popped
      end

      # Discards the queued events of the rolled-back `scope` and its
      # descendants. Top-level rollback also clears unscoped events, matching
      # the existing fiber-queue cleanup. Savepoint rollback leaves them.
      def self.discard_scope(scope : Scope, include_unscoped : Bool = false) : Nil
        queue = Fiber.current.event_publish_queue
        return unless queue
        surviving = queue.reject do |pe|
          event_scope = pe.scope
          event_scope ? event_scope.within?(scope) : include_unscoped
        end
        Fiber.current.event_publish_queue = surviving.empty? ? nil : surviving
      end

      # ── Flush ──────────────────────────────────────────────────────────────

      # Publishes committed and unscoped pending events for the current
      # fiber, then removes only those events from the queue. Events tagged
      # with an open transaction scope stay queued until that transaction
      # commits or rolls back.
      #
      # Raises if `manager` is nil. For tests, set
      # `Publisher.manager = InProcessManager.new`.
      #
      # A failed flush is counted on `Event::Loss` (once per failure, plus
      # the number of publishable events at failure) — losses are counted,
      # not silent.
      def self.flush : Nil
        mgr = @@manager
        raise "Event::Publisher.manager is not set. " \
              "Call Event::Publisher.manager= at startup " \
              "(or use InProcessManager in tests)." if mgr.nil?

        snapshot = queue_snapshot
        return if snapshot.nil? || snapshot[:events].empty?

        begin
          publish_pending(mgr.as(Manager | InProcessManager), snapshot[:events])
        rescue e : Exception
          Log.error { "Event publish flush failed: #{e.message}" }
          Loss.record_flush_failure(snapshot[:events].size)
        ensure
          consume_snapshot(snapshot)
        end
      end

      # Fail-loud flush for a process that ends right after the flush —
      # CLI commands. `flush` counts a lost publish on `Event::Loss`, but a
      # CLI process dies immediately, so a counted loss would be invisible:
      # the operator would see a success exit code over a mutation no
      # consumer ever saw. This variant re-raises instead, so the caller
      # can turn the failure into a non-zero exit. The publishable events are
      # still discarded on failure (at-most-once); open-scope events remain.
      def self.flush! : Nil
        mgr = @@manager
        raise "Event::Publisher.manager is not set. " \
              "Call Event::Publisher.manager= at startup " \
              "(or use InProcessManager in tests)." if mgr.nil?

        snapshot = queue_snapshot
        return if snapshot.nil? || snapshot[:events].empty?

        begin
          publish_pending(mgr.as(Manager | InProcessManager), snapshot[:events])
        ensure
          consume_snapshot(snapshot)
        end
      end

      # Captures the queue head that can publish now: unscoped events and
      # events whose transaction scope has committed. Events enqueued while
      # publishing are outside the snapshot and stay queued.
      private def self.queue_snapshot : {size: Int32, flags: Array(Bool), events: Array(PendingEvent)}?
        queue = Fiber.current.event_publish_queue
        return nil if queue.nil? || queue.empty?

        size = queue.size
        flags = Array(Bool).new(size) do |index|
          scope = queue[index].scope
          scope.nil? || scope.committed?
        end
        events = [] of PendingEvent
        flags.each_with_index { |flag, index| events << queue[index] if flag }
        {size: size, flags: flags, events: events}
      end

      # Removes the snapshot's publishable events from the live queue.
      private def self.consume_snapshot(snapshot : {size: Int32, flags: Array(Bool), events: Array(PendingEvent)}) : Nil
        queue = Fiber.current.event_publish_queue
        return unless queue

        remaining = [] of PendingEvent
        queue.each_with_index do |pe, index|
          drop = index < snapshot[:size] && snapshot[:flags][index]
          remaining << pe unless drop
        end
        Fiber.current.event_publish_queue = remaining.empty? ? nil : remaining
      end

      # The shared publish loop. Raises on the first publish failure —
      # `flush` turns that into a counted loss, `flush!` surfaces it.
      private def self.publish_pending(
        mgr : Manager | InProcessManager,
        events : Array(PendingEvent),
      ) : Nil
        events.each do |pe|
          headers = {
            "actioner_id" => ::JSON::Any.new(pe.actioner_id),
            "domain"      => ::JSON::Any.new(pe.domain),
            "doc_type"    => ::JSON::Any.new(pe.doc_type),
          }
          if mutation_id = pe.mutation_id
            headers["mutation_id"] = ::JSON::Any.new(mutation_id)
          end
          if cause = pe.cause
            headers["cause"] = cause
          elsif cause_struct = pe.cause_struct
            headers["cause"] = cause_struct.to_json_any
          end
          if pe.reentrant
            headers["reentrant"] = ::JSON::Any.new(true)
          end
          # Carry the commit WAL position so a consumer can read on a replica
          # only once it has replayed this commit. Each event uses the commit
          # position of its own transaction scope. Unscoped events fall back
          # to the fiber token. Absent when the read replica is not configured
          # or the transaction wrote nothing.
          event_scope = pe.scope
          lsn = event_scope ? event_scope.committed_lsn : Fiber.current.commit_lsn
          if lsn
            headers["lsn"] = ::JSON::Any.new(lsn.to_s)
          end

          mgr.publish_resource_event(
            domain: pe.domain,
            resource_type: "#{pe.domain}:#{pe.doc_type}",
            resource_id: pe.doc_id,
            event: pe.event,
            payload: pe.payload || {"id" => ::JSON::Any.new(pe.doc_id)},
            headers: headers,
            fanout_channels: pe.fanout_channels,
          )
        end
      end

      # Returns the number of pending events for the current fiber (for
      # diagnostics / specs).
      def self.pending_count : Int32
        queue = Fiber.current.event_publish_queue
        queue.nil? ? 0 : queue.size
      end

      # Discards every pending event of the current fiber without publishing.
      # Services that must clear a whole burst use this explicit method.
      # Transaction rollback uses `discard_scope` instead, so outer frames
      # and other connections keep their events.
      def self.discard : Nil
        Fiber.current.event_publish_queue = nil
      end

      # ── Aggregate child-change event ─────────────────────────────────

      # Enqueues one `child_changed` frame keyed to the **parent** of an
      # owned child mutation. Call it after the child's own mutation event
      # is enqueued; both ride the same fiber-local queue and flush
      # together after the transaction commits.
      #
      # The frame rides the parent's stream (`FACET:RESOURCE:{domain}:
      # {parent_doctype}`) and the parent's per-document fanout channel —
      # the collection channel is skipped, because the payload is an
      # envelope, not a document-id frame.
      #
      # Skips (silently, no frame) when:
      #
      # - the domain is `core` — the doctype-cache subscriber is
      #   channel-keyed and payload-blind, so a frame on a `core.*`
      #   channel would evict caches spuriously;
      # - the cause kind is `cascade` — the parent's own `deleted` frame
      #   covers the teardown;
      # - the child definition is missing or declares no `member_of` —
      #   without ownership there is no parent doctype to key the frame.
      def self.enqueue_child_changed(
        db : DB::Connection,
        domain : String,
        child_doc_type : String,
        child_doc_id : String,
        parent_doc_id : String,
        action : String,
        mutation_id : String,
        actioner_id : String,
        cause : Mutation::Cause? = nil,
        reentrant : Bool = false,
      ) : Nil
        return if domain == "core"

        resolved_cause = (cause || Mutation::Cause.root(Mutation::CauseKind::Request)).resolve(mutation_id)
        return if resolved_cause.kind == Mutation::CauseKind::Cascade

        defn = Doctype::DefinitionStore.fetch(db, "#{domain}.#{child_doc_type}")
        return unless defn

        parent_doctype = defn.member_of
        return unless parent_doctype

        child = {
          "doc_type" => JSON::Any.new(child_doc_type),
          "doc_id"   => JSON::Any.new(child_doc_id),
        }
        parent = {
          "doc_type" => JSON::Any.new(parent_doctype),
          "doc_id"   => JSON::Any.new(parent_doc_id),
        }
        payload = {
          "id"     => JSON::Any.new(parent_doc_id),
          "action" => JSON::Any.new(action),
          "child"  => JSON::Any.new(child),
          "parent" => JSON::Any.new(parent),
        }

        enqueue(
          domain: domain,
          doc_type: parent_doctype,
          doc_id: parent_doc_id,
          event: CHILD_CHANGED,
          mutation_id: mutation_id,
          actioner_id: actioner_id,
          cause: resolved_cause.to_json_any,
          reentrant: reentrant,
          payload: payload,
          fanout_channels: ["fanout:#{domain}.#{parent_doctype}:#{parent_doc_id}"],
          connection: db,
        )
      end
    end
  end
end
