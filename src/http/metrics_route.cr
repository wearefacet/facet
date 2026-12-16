# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "kemal"
require "../metrics"
require "../metrics_collectors"
require "../event/loss"
require "../event/consumer_health"
require "../cron/event_lag_check"
require "../database"
require "../config"
require "../write_limiter"
require "../domain/portable/export"
require "./healthcheck"

module Facet
  module HTTP
    # The Prometheus scrape endpoint: `GET /metrics`.
    #
    # Access is deliberately unauthenticated (like `/Healthcheck`): the
    # edge Caddyfiles do not route `/metrics` to the backend, so the
    # endpoint is only reachable on the backend origin of the private
    # network — that is also the scrape address to configure (e.g.
    # `http://127.0.0.1:3000/metrics`). Through the edge, `/metrics`
    # answers a bare 404 for every method (a reserved probe name, never
    # the SPA fallback), and `/Healthcheck` is the edge readiness probe.
    # See `doc/backend/metrics.md`.
    #
    # Counters accumulate through hooks in the application code; the
    # gauges below are scrape-time views over existing process state and
    # need no hooks.
    module MetricsRoute
      def self.register : Nil
        get "/metrics" do |env|
          env.response.content_type = "text/plain; version=0.0.4; charset=utf-8"
          collect_gauges
          Facet::Metrics.render
        end

        # Record the static build and limiter gauges once at boot. The scrape
        # path also emits them from the same immutable process state.
        record_static_gauges
      end

      # Renders the scrape-time gauges from the live registries before
      # `Facet::Metrics.render` serializes them.
      private def self.collect_gauges : Nil
        record_static_gauges
        collect_heap_gauges

        Event::Loss.snapshot.each do |key, value|
          Metrics.set("facet_event_loss_#{key}_total", value)
        end
        Event::ConsumerHealth.snapshot.each do |consumer|
          Metrics.set("facet_consumer_consecutive_failures", consumer[:consecutive_failures], {"name" => consumer[:name]})
          Metrics.set("facet_consumer_restarts_total", consumer[:restarts], {"name" => consumer[:name]})
        end
        Metrics.set("facet_event_lag_max", Cron::EventLagCheck.max_lag)
        # Read-replica gauges. Emitted only when an entry has a distinct
        # replica; a replica-free deployment produces no such series.
        Facet::Database.each_replica_watermark do |name, wm|
          labels = {"database" => name}
          Metrics.set("facet_db_replica_healthy", wm.healthy? ? 1 : 0, labels)
          Metrics.set("facet_db_replica_lag_bytes", wm.lag_bytes, labels)
          # 1 while the breaker is open — reads served from the fallback pool.
          Metrics.set("facet_db_ro_fallback", wm.tripped? ? 1 : 0, labels)
        end

        # Tenant-wide gauges. Every pod reports the same value; the control
        # plane reads them with `max by (tenant)`.
        Facet::MetricsCollectors::ActiveAccounts.collect.each do |window, count|
          Metrics.set("facet_active_accounts", count, {"window" => window})
        end
        artifact_bytes, artifacts = Facet::MetricsCollectors::Artifacts.collect
        Metrics.set("facet_artifact_bytes", artifact_bytes)
        Metrics.set("facet_artifacts", artifacts)
      end

      # Build identity, process start time, and the installed write-limiter
      # settings. These come from immutable process state, so scratch-time
      # re-emission is cheap and keeps the series after a registry reset.
      private def self.record_static_gauges : Nil
        Metrics.set("facet_build_info", 1, {"version" => FACET_VERSION, "commit" => FACET_GIT_COMMIT})
        Metrics.set("facet_process_start_time_seconds", Healthcheck::STARTED_AT.to_unix)

        config = Facet::WriteLimiter.config || Facet::Config.instance.write_limiter
        if config.disabled?
          metric_class = {"interactive", "bulk"}
          metric_class.each do |klass|
            labels = {"class" => klass}
            Metrics.set("facet_write_limit_rate", 0, labels)
            Metrics.set("facet_write_limit_burst", 0, labels)
          end
          Metrics.set("facet_write_limit_replicas", 0)
          Metrics.set("facet_write_limit_max_concurrency", 0)
        else
          Metrics.set("facet_write_limit_rate", config.effective_rate, {"class" => "interactive"})
          Metrics.set("facet_write_limit_rate", config.effective_bulk_rate, {"class" => "bulk"})
          Metrics.set("facet_write_limit_burst", config.effective_burst, {"class" => "interactive"})
          Metrics.set("facet_write_limit_burst", config.effective_bulk_burst, {"class" => "bulk"})
          Metrics.set("facet_write_limit_replicas", config.replicas)
          Metrics.set("facet_write_limit_max_concurrency", config.max_concurrency)
        end
      end

      # Crystal GC heap gauges and the effective heap cap.
      private def self.collect_heap_gauges : Nil
        stats = GC.stats
        Metrics.set("facet_gc_heap_bytes", stats.heap_size)
        Metrics.set("facet_gc_heap_free_bytes", stats.free_bytes)
        Metrics.set("facet_gc_heap_max_bytes", effective_heap_max_bytes)
      end

      # `GC_MAXIMUM_HEAP_SIZE` wins when set and numeric; else
      # `memory.max_heap_mb`; else 0 (uncapped).
      private def self.effective_heap_max_bytes : Int64
        if raw = ENV["GC_MAXIMUM_HEAP_SIZE"]?
          if value = raw.strip.to_i64?
            return value > 0 ? value : 0_i64
          end
        end
        max_mb = Facet::Config.instance.memory.max_heap_mb
        max_mb > 0 ? max_mb.to_i64 * 1024_i64 * 1024_i64 : 0_i64
      end
    end
  end
end
