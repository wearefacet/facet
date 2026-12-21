# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "mutex"

# Facet's git commit, embedded at compile time from the build environment
# (the `FACET_GIT_COMMIT` Docker build arg). `unknown` when it is absent.
FACET_GIT_COMMIT = begin
  value = {{ env("FACET_GIT_COMMIT") || "" }}
  value.empty? ? "unknown" : value
end

module Facet
  # In-process metrics registry rendered on `GET /metrics` in the
  # Prometheus text exposition format 0.0.4.
  #
  # The OpenTelemetry shard carries a traces-only API — no metrics — so
  # the registry is a small, local series store: counters and gauges
  # keyed by metric name plus a bounded label set, guarded by a mutex.
  # Same posture as `Event::Loss` and `Event::ConsumerHealth`:
  # process-wide, reset on restart, no new shard dependency. Multi-instance
  # deployments scrape every process; Prometheus does the aggregation.
  #
  # ## Cardinality policy
  #
  # Labels must come from bounded sets (job kind, HTTP method, status
  # class, first path segment, consumer-group name, task id). The sets
  # are declared in the metric catalog (see `doc/backend/metrics.md`)
  # and enforced by review, not at runtime — a label with unbounded
  # cardinality (document id, tenant) must never reach `inc` / `set`.
  #
  # See `doc/backend/metrics.md`.
  module Metrics
    # One stored series: the rendered label set (also the lookup key) and
    # the current value. A reference type — counters and gauges mutate
    # through the registry's hash, never through a copy.
    private class Series
      property value : Float64
      getter labels : Hash(String, String)
      getter label_key : String

      def initialize(@labels : Hash(String, String), @label_key : String, @value : Float64 = 0.0)
      end
    end

    # Catalog metadata for one metric name: the exposition type and the
    # HELP line. Names missing from the catalog render as counters with a
    # generic help line.
    private record MetricMeta, kind : String, help : String

    private CATALOG = {
      "facet_events_published_total"                  => MetricMeta.new("counter", "Resource events written to the Redis streams by this process."),
      "facet_messages_processed_total"                => MetricMeta.new("counter", "Stream messages dispatched to a subscription handler, per consumer group."),
      "facet_jobs_enqueued_total"                     => MetricMeta.new("counter", "Background job rows inserted, per kind."),
      "facet_jobs_claimed_total"                      => MetricMeta.new("counter", "Background job rows claimed by the worker, per kind."),
      "facet_jobs_succeeded_total"                    => MetricMeta.new("counter", "Background job attempts written as succeeded, per kind."),
      "facet_jobs_failed_total"                       => MetricMeta.new("counter", "Background job attempts written as failed, per kind."),
      "facet_jobs_abandoned_total"                    => MetricMeta.new("counter", "Background job rows requeued by the expired-lease sweep, per kind."),
      "facet_http_requests_total"                     => MetricMeta.new("counter", "HTTP requests handled, by method, route group, and status class."),
      "facet_db_checkout_total"                       => MetricMeta.new("counter", "Pooled connection checkouts, by database entry and pool role (rw/ro)."),
      "facet_db_read_route_total"                     => MetricMeta.new("counter", "Read routing decisions, by target (ro/rw) and reason. Emitted only when a read replica is configured."),
      "facet_db_replica_wait_seconds"                 => MetricMeta.new("histogram", "Seconds a read waited for the replica to replay its minimum LSN."),
      "facet_db_replica_healthy"                      => MetricMeta.new("gauge", "1 when the last replica watermark poll is fresh, else 0."),
      "facet_db_replica_lag_bytes"                    => MetricMeta.new("gauge", "Primary WAL position minus replica replay position, in bytes, at the last sample."),
      "facet_db_ro_fallback"                          => MetricMeta.new("gauge", "1 while the replica circuit breaker is open — reads are served from the read-only fallback pool at the primary URL."),
      "facet_db_poisoned_discards_total"              => MetricMeta.new("counter", "Pooled connections discarded at release because a response was still queued on their socket (abandoned result set)."),
      "facet_cron_task_runs_total"                    => MetricMeta.new("counter", "Cron task firings that completed without raising, per task id."),
      "facet_cron_task_failures_total"                => MetricMeta.new("counter", "Cron task firings that raised, per task id."),
      "facet_cron_task_lease_skips_total"             => MetricMeta.new("counter", "Cron task dispatches skipped because another instance holds the tick lease, per task id."),
      "facet_event_loss_publish_flush_failures_total" => MetricMeta.new("counter", "Failed Event::Publisher.flush calls since process start."),
      "facet_event_loss_publish_events_dropped_total" => MetricMeta.new("counter", "Events dropped by failed publish flushes since process start."),
      "facet_event_loss_messages_dropped_total"       => MetricMeta.new("counter", "Dispatched messages swallowed by handler errors since process start."),
      "facet_consumer_consecutive_failures"           => MetricMeta.new("gauge", "Consecutive failed loop turns per stream consumer group."),
      "facet_consumer_restarts_total"                 => MetricMeta.new("counter", "Supervised fiber restarts per stream consumer group since process start."),
      "facet_event_lag_max"                           => MetricMeta.new("gauge", "Maximum consumer-group lag observed by the last Cron::EventLagCheck pass."),
      "facet_fiber_restarts_total"                    => MetricMeta.new("counter", "Supervised fiber restarts, by fiber name, since process start."),
      "facet_fiber_loop_errors_total"                 => MetricMeta.new("counter", "Long-lived loop turns that rescued an exception, by fiber name."),
      "facet_write_throttle_wait_seconds"             => MetricMeta.new("histogram", "Seconds a read-write checkout waited on the write limiter, by request class."),
      "facet_write_throttled_total"                   => MetricMeta.new("counter", "Interactive requests refused with WriteThrottled, by request class."),
      "facet_write_mutations_total"                   => MetricMeta.new("counter", "Mutations committed through the write limiter, by request class."),
      "facet_write_inflight"                          => MetricMeta.new("gauge", "Read-write transactions in flight under the write limiter."),
      "facet_http_request_duration_seconds"           => MetricMeta.new("histogram", "HTTP request duration in seconds, by route group. Per-process: aggregate with sum."),
      "facet_assistant_tokens_total"                  => MetricMeta.new("counter", "Assistant tokens written to the usage ledger, by direction and estimate flag. Per-process: aggregate with sum."),
      "facet_active_accounts"                         => MetricMeta.new("gauge", "Accounts active in the requested window. Tenant-wide: aggregate with max."),
      "facet_artifact_bytes"                          => MetricMeta.new("gauge", "Total size in bytes of live artifacts. Tenant-wide: aggregate with max."),
      "facet_artifacts"                               => MetricMeta.new("gauge", "Number of live artifacts. Tenant-wide: aggregate with max."),
      "facet_build_info"                              => MetricMeta.new("gauge", "Build identity, always 1. Per-process: aggregate with sum."),
      "facet_write_limit_rate"                        => MetricMeta.new("gauge", "Configured write limiter rate per pod, in requests per second, by class. Per-process: aggregate with sum."),
      "facet_write_limit_burst"                       => MetricMeta.new("gauge", "Configured write limiter burst per pod, by class. Per-process: aggregate with sum."),
      "facet_write_limit_replicas"                    => MetricMeta.new("gauge", "Configured write limiter replica count. Per-process: aggregate with sum."),
      "facet_write_limit_max_concurrency"             => MetricMeta.new("gauge", "Configured write limiter concurrency cap per pod. Per-process: aggregate with sum."),
      "facet_process_start_time_seconds"              => MetricMeta.new("gauge", "Unix start time of this process. Per-process: aggregate with sum."),
      "facet_gc_heap_bytes"                           => MetricMeta.new("gauge", "Crystal GC heap size in bytes. Per-process: aggregate with sum."),
      "facet_gc_heap_free_bytes"                      => MetricMeta.new("gauge", "Crystal GC free heap bytes. Per-process: aggregate with sum."),
      "facet_gc_heap_max_bytes"                       => MetricMeta.new("gauge", "Effective Crystal GC heap cap in bytes, or 0 when uncapped. Per-process: aggregate with sum."),
      "facet_metrics_collect_errors_total"            => MetricMeta.new("counter", "Scrape-time metric collector failures, by collector. Per-process: aggregate with sum."),
    }

    # Cumulative histogram buckets, in seconds. Prometheus-style `le`
    # boundaries: each series exposes one counter per boundary plus `_sum`
    # and `_count`.
    HISTOGRAM_BUCKETS = [0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0, 60.0]

    @@series = {} of String => Hash(String, Series)
    # Histogram state, keyed by name then label key. Each entry holds the
    # cumulative bucket counts, the running sum and the sample count.
    @@histograms = {} of String => Hash(String, Histogram)
    @@mutex = Mutex.new

    # A histogram's accumulated state: cumulative bucket counts (aligned to
    # `HISTOGRAM_BUCKETS`), the running sum and the observation count.
    private class Histogram
      getter buckets : Array(Float64)
      property sum : Float64
      property count : Float64
      getter labels : Hash(String, String)
      getter label_key : String

      def initialize(@labels : Hash(String, String), @label_key : String)
        @buckets = Array(Float64).new(HISTOGRAM_BUCKETS.size, 0.0)
        @sum = 0.0
        @count = 0.0
      end
    end

    # Increments a counter by `by` (default 1).
    def self.inc(name : String, labels : Hash(String, String)? = nil, by : Int = 1) : Nil
      @@mutex.synchronize do
        series(name, labels).value += by
      end
    end

    # Sets a gauge (or a scrape-sourced counter) to `value`.
    def self.set(name : String, value : Number, labels : Hash(String, String)? = nil) : Nil
      @@mutex.synchronize do
        series(name, labels).value = value.to_f
      end
    end

    # Returns the current value of one series. Spec and diagnostics use.
    def self.value(name : String, labels : Hash(String, String)? = nil) : Float64
      @@mutex.synchronize do
        by_name = @@series[name]?
        found = by_name.try(&.fetch(label_key(labels), nil))
        found ? found.value : 0.0
      end
    end

    # Records one observation into a histogram series.
    def self.histogram_observe(name : String, value : Number, labels : Hash(String, String)? = nil) : Nil
      sample = value.to_f
      @@mutex.synchronize do
        key = label_key(labels)
        by_name = (@@histograms[name] ||= {} of String => Histogram)
        hist = by_name[key] ||= Histogram.new(labels ? labels.dup : {} of String => String, key)
        HISTOGRAM_BUCKETS.each_with_index do |bound, i|
          hist.buckets[i] += 1.0 if sample <= bound
        end
        hist.sum += sample
        hist.count += 1.0
      end
    end

    # Returns the observation count of one histogram series. Spec support.
    def self.histogram_count(name : String, labels : Hash(String, String)? = nil) : Float64
      @@mutex.synchronize do
        @@histograms[name]?.try(&.fetch(label_key(labels), nil)).try(&.count) || 0.0
      end
    end

    # Deletes one label set from the series and histogram stores. Empty metric
    # families are removed too. New observations can create the label set again.
    def self.delete(name : String, labels : Hash(String, String)? = nil) : Nil
      key = label_key(labels)
      @@mutex.synchronize do
        if by_name = @@series[name]?
          by_name.delete(key)
          @@series.delete(name) if by_name.empty?
        end
        if by_name = @@histograms[name]?
          by_name.delete(key)
          @@histograms.delete(name) if by_name.empty?
        end
      end
    end

    # Renders the whole registry as Prometheus text exposition 0.0.4:
    # one `# HELP` / `# TYPE` pair per metric name, then one sample per
    # series, names sorted, series sorted by label set.
    def self.render : String
      String.build do |io|
        @@mutex.synchronize do
          names = CATALOG.keys + @@series.keys + @@histograms.keys
          names.uniq!
          names.sort!
          names.each do |name|
            meta = CATALOG[name]?
            io << "# HELP " << name << ' ' << (meta ? meta.help : "(undocumented metric)") << '\n'
            io << "# TYPE " << name << ' ' << (meta ? meta.kind : "counter") << '\n'
            if series = @@series[name]?
              series.values.sort_by!(&.label_key).each do |s|
                io << name
                io << '{' << s.label_key << '}' unless s.label_key.empty?
                io << ' ' << format_value(s.value) << '\n'
              end
            end
            if hists = @@histograms[name]?
              render_histograms(io, name, hists)
            end
          end
        end
      end
    end

    # Clears every series. Spec support only.
    def self.reset : Nil
      @@mutex.synchronize do
        @@series.clear
        @@histograms.clear
      end
    end

    # Renders one histogram family: one cumulative counter per bucket
    # (with `le`), then `_sum` and `_count`.
    private def self.render_histograms(io : IO, name : String, hists : Hash(String, Histogram)) : Nil
      hists.values.sort_by!(&.label_key).each do |hist|
        HISTOGRAM_BUCKETS.each_with_index do |bound, i|
          io << name << "_bucket{"
          io << hist.label_key << ',' unless hist.label_key.empty?
          io << "le=\"" << bound.to_s << "\"} " << format_value(hist.buckets[i]) << '\n'
        end
        io << name << "_bucket{"
        io << hist.label_key << ',' unless hist.label_key.empty?
        io << "le=\"+Inf\"} " << format_value(hist.count) << '\n'
        io << name << "_sum"
        io << '{' << hist.label_key << '}' unless hist.label_key.empty?
        io << ' ' << format_value(hist.sum) << '\n'
        io << name << "_count"
        io << '{' << hist.label_key << '}' unless hist.label_key.empty?
        io << ' ' << format_value(hist.count) << '\n'
      end
    end

    private def self.series(name : String, labels : Hash(String, String)?) : Series
      key = label_key(labels)
      by_name = (@@series[name] ||= {} of String => Series)
      by_name[key] ||= Series.new(labels ? labels.dup : {} of String => String, key)
    end

    # Canonical, sorted `k="v"` pair list — the series identity and the
    # rendering form in one.
    private def self.label_key(labels : Hash(String, String)?) : String
      return "" unless labels
      keys = labels.keys
      keys.sort!
      String.build do |io|
        keys.each_with_index do |k, i|
          io << ',' if i > 0
          io << k << "=\"" << escape_label_value(labels[k]) << '"'
        end
      end
    end

    private def self.escape_label_value(value : String) : String
      value.gsub('\\', "\\\\").gsub('"', "\\\"").gsub('\n', "\\n")
    end

    # Integer values render without a decimal point — counters stay
    # human-readable and Prometheus keeps full integer precision below
    # 2^53.
    private def self.format_value(value : Float64) : String
      int = value.trunc
      if int == value && int.abs < 9_007_199_254_740_992.0
        int.to_i64.to_s
      else
        value.to_s
      end
    end
  end
end
