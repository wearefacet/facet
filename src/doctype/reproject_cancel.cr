# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "redis"
require "../iam/redis"

module Facet
  module Doctype
    # Redis cancel signal for `Doctype::Reproject` runs.
    #
    # A re-project run can outlive the reason it was started: an operator
    # (or a second enqueue) starts a newer run while an older one is still
    # streaming. The newer run's enqueue signals the doctype's cancel key;
    # the older run checks the key once per keyset page and stops when a
    # run id it does not own is current.
    #
    # ## Contract
    #
    # - `signal(qualified, run_id)` marks *run_id* as the current run for
    #   the doctype. Any live or queued run whose own run id differs stops
    #   at its next check — including a queued job that has not started
    #   yet (its start check sees the newer id).
    # - The key carries a short TTL (`TTL_SECONDS`, 10 minutes): the signal
    #   only needs to outlive the page interval of the run it stops, and
    #   the TTL self-cleans the key when no run is aborted.
    # - Every Redis touch is **best-effort and fail-open**. A Redis outage
    #   cancels nothing and stops no run; the definition-drift guard in
    #   `Reproject` keeps concurrent runs correct regardless (a run never
    #   writes values from an outdated definition), so the signal is a
    #   liveness optimisation, not a correctness mechanism.
    module ReprojectCancel
      Log = ::Log.for("facet.doctype.reproject_cancel")

      KEY_PREFIX = "facet:reproject:cancel:"

      # The signal only has to outlive the page interval of a live run
      # (pages are short — one keyset page of `batch_size` rows). Ten
      # minutes bounds the key's lifetime; a queued job that starts after
      # expiry re-checks the definition version, which is the correctness
      # guard anyway.
      TTL_SECONDS = 600

      def self.key(qualified_doctype : String) : String
        "#{KEY_PREFIX}#{qualified_doctype}"
      end

      # Marks *run_id* as the current run for *qualified_doctype*. Called
      # by the enqueue route before the job row lands.
      def self.signal(qualified_doctype : String, run_id : String) : Nil
        Facet::Redis.with_client do |redis|
          redis.set(key(qualified_doctype), run_id, ex: TTL_SECONDS)
        end
      rescue ex : Exception
        Log.warn(exception: ex) do
          "reproject cancel signal failed for #{qualified_doctype} — a live run will not be cancelled; " \
          "the definition-version guard still protects the corpus"
        end
      end

      # Opens the connection one producer run reuses for its per-page
      # checks (one connection per run, not one per page). The caller owns
      # a successful client and must close it. A failed ping closes the
      # client before returning nil — the caller then skips every check.
      def self.open : ::Redis::Client?
        client = Facet::Redis.client
        begin
          client.ping
          client
        rescue ex : Exception
          begin
            client.close
          rescue
            # Best-effort close after the failed ping.
          end
          Log.warn(exception: ex) { "reproject cancel checks disabled — Redis is unreachable" }
          nil
        end
      rescue ex : Exception
        Log.warn(exception: ex) { "reproject cancel checks disabled — Redis is unreachable" }
        nil
      end

      # True when a run id other than *run_id* currently owns the doctype's
      # cancel key. A nil client (Redis unreachable at open) never cancels.
      def self.cancelled?(client : ::Redis::Client?, qualified_doctype : String, run_id : String) : Bool
        return false if client.nil?
        value = client.get(key(qualified_doctype))
        !value.nil? && value != run_id
      rescue ex : Exception
        Log.warn(exception: ex) { "reproject cancel check failed for #{qualified_doctype} — continuing" }
        false
      end
    end
  end
end
