# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "pg"
require "../lsn"
require "../fiber_state"

module Facet
  module Event
    module Publisher
      # One active transaction frame on one connection.
      #
      # `Database.with_transaction` pushes a scope when it issues BEGIN or
      # SAVEPOINT and pops it when that frame commits or rolls back. A nested
      # scope records its parent on the same connection, so an event enqueued
      # in a released savepoint stays attributed to its enclosing frame. A
      # rollback discards every event tagged with the popped scope or with a
      # descendant.
      #
      # The scope also owns the transaction's write counters and its
      # end-of-transaction callbacks. A released savepoint merges its counters
      # and callbacks into its parent. A rolled-back savepoint discards them.
      class Scope
        getter parent : Scope?
        getter connection : DB::Connection

        # Mutations counted for the write limiter when it is enabled.
        property mutation_count : Int32 = 0
        # Mutations counted for the commit-LSN capture.
        property lsn_mutation_count : Int32 = 0
        # The WAL position of this frame's outermost commit.
        property commit_lsn : Facet::LSN?
        # True after the outermost transaction on this connection commits.
        # Separate from `commit_lsn`: a commit without a replica still commits.
        property? committed_flag : Bool = false
        getter after_commit_callbacks : Array(Proc(Nil))
        getter after_finish_callbacks : Array(Proc(Nil))

        def initialize(@parent : Scope?, @connection : DB::Connection)
          @after_commit_callbacks = [] of Proc(Nil)
          @after_finish_callbacks = [] of Proc(Nil)
        end

        # True when this scope is `ancestor` or is nested inside it.
        def within?(ancestor : Scope) : Bool
          return false unless connection.same?(ancestor.connection)
          scope : Scope? = self
          while scope
            return true if scope.same?(ancestor)
            scope = scope.parent
          end
          false
        end

        # The outermost frame on this connection.
        def root : Scope
          scope = self
          while enclosing = scope.parent
            scope = enclosing
          end
          scope
        end

        # True when the outermost frame that contains this scope committed.
        def committed? : Bool
          root.committed_flag?
        end

        # Marks the outermost frame as committed. Called after COMMIT succeeds.
        def mark_committed! : Nil
          root.committed_flag = true
        end

        # The commit position of the outermost frame that contains this scope.
        def committed_lsn : Facet::LSN?
          root.commit_lsn
        end

        def note_mutation(*, limiter : Bool) : Nil
          self.mutation_count += 1 if limiter
          self.lsn_mutation_count += 1
        end

        def add_after_commit(&block : -> Nil) : Nil
          after_commit_callbacks << block
        end

        def add_after_finish(&block : -> Nil) : Nil
          after_finish_callbacks << block
        end

        # Merges a released savepoint frame into its enclosing frame.
        def merge_into(enclosing : Scope) : Nil
          enclosing.mutation_count += mutation_count
          enclosing.lsn_mutation_count += lsn_mutation_count
          enclosing.after_commit_callbacks.concat(after_commit_callbacks)
          enclosing.after_finish_callbacks.concat(after_finish_callbacks)
        end
      end
    end
  end
end
