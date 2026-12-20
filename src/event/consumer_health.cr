# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../util/string_util"
require "../metrics"

module Facet
  module Event
    # Process-wide consumer-health registry for the stream subscriber fibers.
    #
    # `Subscriber::Stream` registers its consumer group on `start` and
    # unregisters on `stop`; the run loop reports one failure per failed turn
    # and one success per clean turn, and the fiber supervisor reports
    # restarts. Reports for unregistered keys are no-ops — a consumer is
    # registered before its fibers spawn, so a post-stop report cannot
    # linger.
    #
    # Keys are consumer group names (`hr`, `cg:repl:hr`, …) and are unique
    # per process. The registry is in-process and reset on restart.
    # `GET /Healthcheck` renders the snapshot as the `events` object and
    # returns 503 while any consumer has consecutive failures — the loud,
    # self-healing degraded state (`doc/backend/event.md` → Supervision
    # and error backoff).
    module ConsumerHealth
      # One consumer's health record.
      class State
        getter name : String
        property consecutive_failures : Int32 = 0
        property restarts : Int32 = 0
        property last_success_at : Time? = nil
        property last_error : String? = nil

        def initialize(@name : String)
        end
      end

      MESSAGE_METRIC = "facet_messages_processed_total"
      HEALTH_METRICS = ["facet_consumer_consecutive_failures", "facet_consumer_restarts_total"]
      LABEL_PREFIXES = {
        "cg:repl:"     => "replication",
        "cg:hooks:"    => "hooks",
        "cg:webhooks:" => "webhook",
        "cg:sidecar:"  => "sidecar",
      }
      DEFAULT_LABEL = "stream"

      @@states = {} of String => State
      @@consumer_label_counts = {} of String => Int32
      @@mutex = Mutex.new

      # Returns the bounded label for the message counter. Health metrics keep
      # the raw consumer name so the health endpoint keeps its per-consumer view.
      def self.metric_label(key : String) : String
        LABEL_PREFIXES.each do |prefix, label|
          return label if key.starts_with?(prefix)
        end
        DEFAULT_LABEL
      end

      # Registers a consumer. Re-registering keeps the existing state and does
      # not add another owner to the shared message-label count.
      def self.register(key : String) : Nil
        @@mutex.synchronize do
          return if @@states.has_key?(key)
          state(key)
          label = metric_label(key)
          @@consumer_label_counts[label] = @@consumer_label_counts.fetch(label, 0) + 1
        end
      end

      # Removes a consumer and its health series. The shared message series is
      # deleted only when its last active consumer leaves. No-op for an unknown key.
      def self.unregister(key : String) : Nil
        last_label = @@mutex.synchronize do
          return unless @@states.delete(key)

          label = metric_label(key)
          count = @@consumer_label_counts.fetch(label, 0)
          if count <= 1
            @@consumer_label_counts.delete(label)
            label
          else
            @@consumer_label_counts[label] = count - 1
            nil
          end
        end

        HEALTH_METRICS.each do |metric|
          Metrics.delete(metric, {"name" => key})
        end
        if label = last_label
          Metrics.delete(MESSAGE_METRIC, {"consumer" => label})
        end
      end

      # Records one failed loop turn for the consumer.
      def self.report_failure(key : String, error : Exception) : Nil
        @@mutex.synchronize do
          return unless s = @@states[key]?
          s.consecutive_failures += 1
          s.last_error = Util::StringUtil.truncate(error.message || error.class.name, 200)
        end
      end

      # Records one successful loop turn: clears the failure streak and
      # stamps the success time.
      def self.report_success(key : String) : Nil
        @@mutex.synchronize do
          return unless s = @@states[key]?
          s.consecutive_failures = 0
          s.last_success_at = Time.utc
        end
      end

      # Records one supervised fiber restart for the consumer.
      def self.report_restart(key : String) : Nil
        @@mutex.synchronize do
          return unless s = @@states[key]?
          s.restarts += 1
        end
      end

      # True when at least one registered consumer has consecutive failures.
      def self.degraded? : Bool
        @@mutex.synchronize { @@states.each_value.any? { |s| s.consecutive_failures > 0 } }
      end

      # One entry per registered consumer, sorted by name.
      def self.snapshot : Array(NamedTuple(name: String, consecutive_failures: Int32, restarts: Int32, last_success_at: String?, last_error: String?))
        @@mutex.synchronize do
          @@states.values.sort_by!(&.name).map do |s|
            {
              name:                 s.name,
              consecutive_failures: s.consecutive_failures,
              restarts:             s.restarts,
              last_success_at:      s.last_success_at.try(&.to_rfc3339),
              last_error:           s.last_error,
            }
          end
        end
      end

      # Clears every entry and its owned metric series. Spec support only.
      def self.reset : Nil
        keys = @@mutex.synchronize do
          current = @@states.keys
          @@states.clear
          @@consumer_label_counts.clear
          current
        end
        keys.each do |key|
          HEALTH_METRICS.each do |metric|
            Metrics.delete(metric, {"name" => key})
          end
        end
        (LABEL_PREFIXES.values + [DEFAULT_LABEL]).uniq.each do |label|
          Metrics.delete(MESSAGE_METRIC, {"consumer" => label})
        end
      end

      private def self.state(key : String) : State
        @@states[key] ||= State.new(key)
      end
    end
  end
end
