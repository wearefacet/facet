# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "mutex"
require "./metrics"
require "./config"
require "./database"
require "./iam/redis_session"

module Facet
  # Scrape-time collectors for tenant-wide metrics.
  #
  # Each collector caches its value in-process with a TTL. The scrape path
  # refreshes the cache lazily. A refresh runs in a bounded fiber and never
  # blocks the scrape for more than `REFRESH_TIMEOUT`. A failed refresh keeps
  # the last value, increments `facet_metrics_collect_errors_total`, and logs
  # one WARN.
  module MetricsCollectors
    Log = ::Log.for("facet.metrics.collectors")

    # Upper bound on one scrape-time refresh. The scrape keeps the cached
    # value when a collector takes longer.
    REFRESH_TIMEOUT = 100.milliseconds

    # One refresh attempt. The shared flag prevents a timeout and a late
    # failure from reporting the same attempt twice.
    private class Attempt
      property? timed_out : Bool = false
    end

    # Bounded-TTL cache with a lazy, timeboxed refresh.
    class TtlCache(T)
      getter collector : String
      @value : T
      @fetched_at : Time::Instant?
      @in_flight : Bool
      @mutex : Mutex

      def initialize(@collector : String, @ttl : Time::Span, @initial : T)
        @value = @initial
        @fetched_at = nil
        @in_flight = false
        @mutex = Mutex.new
      end

      # Returns the cached value. Refreshes it when the TTL expired.
      def get(&block : -> T) : T
        now = Time.instant
        should_refresh = @mutex.synchronize do
          if @in_flight
            false
          elsif (fetched = @fetched_at) && (now - fetched) < @ttl
            false
          else
            @in_flight = true
            true
          end
        end
        return current unless should_refresh
        refresh(block)
      end

      # Clears the cached value and timestamp. Spec support only.
      def reset : Nil
        @mutex.synchronize do
          @value = @initial
          @fetched_at = nil
          @in_flight = false
        end
      end

      # Marks the value stale but keeps it. Spec support for failure paths.
      def expire! : Nil
        @mutex.synchronize { @fetched_at = nil }
      end

      private def current : T
        @mutex.synchronize { @value }
      end

      private def refresh(block : -> T) : T
        attempt = Attempt.new
        done = Channel(Nil).new(1)

        spawn do
          begin
            fetched = block.call
            @mutex.synchronize do
              @value = fetched
              @fetched_at = Time.instant
              @in_flight = false
            end
          rescue ex
            report = @mutex.synchronize do
              @in_flight = false
              own = !attempt.timed_out?
              attempt.timed_out = true if own
              own
            end
            if report
              Metrics.inc("facet_metrics_collect_errors_total", {"collector" => @collector})
              Log.warn(exception: ex) do
                "Metrics collector '#{@collector}' refresh failed; keeping the last value"
              end
            end
          ensure
            done.send(nil)
          end
        end

        select
        when done.receive
        when timeout(REFRESH_TIMEOUT)
          report = @mutex.synchronize do
            own = !attempt.timed_out?
            attempt.timed_out = true if own
            own
          end
          if report
            Metrics.inc("facet_metrics_collect_errors_total", {"collector" => @collector})
            Log.warn do
              "Metrics collector '#{@collector}' refresh exceeded " \
              "#{REFRESH_TIMEOUT.total_milliseconds.to_i} ms; keeping the last value"
            end
          end
        end

        current
      end
    end

    # Active accounts over a shared Redis sorted set.
    #
    # The key holds `account_id -> last-seen unix timestamp`. A touch is
    # throttled per process to one ZADD per account per 60 s. The scrape read
    # trims entries older than 7 days, then counts the three windows.
    module ActiveAccounts
      KEY            = "metrics:active_accounts"
      TOUCH_INTERVAL = 60.seconds
      CACHE_TTL      = 30.seconds
      WINDOWS        = {"5m" => 300_i64, "1d" => 86_400_i64, "7d" => 604_800_i64}
      Log            = ::Log.for("facet.metrics.active_accounts")
      EMPTY_COUNTS   = {"5m" => 0.0, "1d" => 0.0, "7d" => 0.0}
      @@cache = TtlCache(Hash(String, Float64)).new("active_accounts", CACHE_TTL, EMPTY_COUNTS)
      @@last_touch = {} of String => Time::Instant
      @@touch_mutex = Mutex.new
      @@redis_mutex = Mutex.new
      @@redis : ::Redis::Client? = nil
      @@redis_url : String? = nil

      # Records one account activity. Anonymous and system identities are
      # ignored. Errors are logged at DEBUG and never reach the request.
      def self.touch(account_id : String?) : Nil
        return unless account_id
        return if account_id.empty? || account_id == "anonymous" || account_id == "system"

        now = Time.instant
        throttled = @@touch_mutex.synchronize do
          last = @@last_touch[account_id]?
          if last && (now - last) < TOUCH_INTERVAL
            true
          else
            @@last_touch[account_id] = now
            false
          end
        end
        return if throttled

        redis_client.zadd(KEY, Time.utc.to_unix.to_i64, account_id)
      rescue ex
        Log.debug(exception: ex) { "Active-account touch failed; continuing without it" }
      end

      # Returns the active-account count for each window.
      def self.collect : Hash(String, Float64)
        @@cache.get do
          now = Time.utc.to_unix.to_i64
          client = redis_client
          client.zremrangebyscore(KEY, "-inf", (now - WINDOWS["7d"]).to_s)
          counts = {} of String => Float64
          WINDOWS.each do |window, seconds|
            reply = client.zcount(KEY, (now - seconds).to_s, "+inf")
            counts[window] = reply.is_a?(Int64) ? reply.to_f : 0.0
          end
          counts
        end
      end

      # Clears the touch throttle and the cached counts. Spec support only.
      def self.reset! : Nil
        @@touch_mutex.synchronize { @@last_touch.clear }
        @@cache.reset
      end

      # Marks the cached counts stale but keeps them. Spec support only.
      def self.expire_cache! : Nil
        @@cache.expire!
      end

      private def self.redis_client : ::Redis::Client
        url = Facet::Config.instance.event.url
        @@redis_mutex.synchronize do
          if client = @@redis
            return client if @@redis_url == url
            begin
              client.close
            rescue
              # Best-effort close of the superseded client.
            end
          end
          client = Facet::IAM::RedisSession.redis
          @@redis = client
          @@redis_url = url
          client
        end
      end
    end

    # Live artifact count and byte total from the `artifacts` table.
    module Artifacts
      CACHE_TTL = 300.seconds
      @@cache = TtlCache({Int64, Int64}).new("artifacts", CACHE_TTL, {0_i64, 0_i64})

      # Returns `{total_bytes, live_count}`.
      def self.collect : {Int64, Int64}
        @@cache.get do
          Database.with_db(:read_only) do |db|
            db.query_one(
              "SELECT coalesce(sum(size), 0)::bigint, count(*)::bigint " \
              "FROM artifacts WHERE deleted_at IS NULL",
              as: {Int64, Int64},
            )
          end
        end
      end

      # Clears the cached counts. Spec support only.
      def self.reset! : Nil
        @@cache.reset
      end

      # Marks the cached counts stale but keeps them. Spec support only.
      def self.expire_cache! : Nil
        @@cache.expire!
      end
    end

    # Clears every collector cache and the touch throttle. Spec support only.
    def self.reset! : Nil
      ActiveAccounts.reset!
      Artifacts.reset!
    end
  end
end
