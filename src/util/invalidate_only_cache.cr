# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./cache_freshness"

module Facet
  module Util
    # Invalidate-only process cache: one immutable snapshot of *T*, rebuilt
    # lazily on the next `fetch` after `mark_stale`, with a monotonic freshness
    # stamp bounded by `Util::CacheFreshness`. The warm path is lock-free (one
    # reference read plus the freshness check); rebuilds happen under a mutex
    # and may be duplicated under contention, which is safe for idempotent
    # reads.
    #
    # Subclasses implement `rebuild : T`. Callers use `fetch` for the current
    # snapshot and `mark_stale` when a fanout signals changed state.
    abstract class InvalidateOnlyCache(T)
      @entry : {T, Time::Instant}? = nil
      @mutex = Mutex.new

      # Returns the current snapshot, rebuilding when it is absent or past the
      # staleness bound.
      def fetch : T
        current = @entry
        return current[0] if current && !CacheFreshness.expired?(current[1])
        @mutex.synchronize do
          current = @entry
          next current[0] if current && !CacheFreshness.expired?(current[1])
          fresh = {rebuild, CacheFreshness.now}
          @entry = fresh
          fresh[0]
        end
      end

      # Marks the snapshot stale so the next `fetch` rebuilds from the source.
      def mark_stale : Nil
        @mutex.synchronize { @entry = nil }
      end

      # Forces a rebuild on the next `fetch`. Alias for `mark_stale`.
      def reset : Nil
        mark_stale
      end

      # Builds a fresh snapshot from the source. Subclasses implement this.
      protected abstract def rebuild : T
    end
  end
end
