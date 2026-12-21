# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "redis"
require "../config"
require "../metrics_collectors"

module Facet
  module Cron
    # Trims the shared active-account sorted set without a metrics scrape.
    # Each process starts its own local throttle sweep on the first touch.
    class MetricsActiveAccountsTrim
      Log = ::Log.for("facet.cron.metrics_active_accounts_trim")

      TASK_ID      = "metrics.active_accounts_trim"
      SCHEDULE_KEY = "metrics.active_accounts_trim_cron"
      CRON         = "*/5 * * * *"

      # Runs one trim pass against the configured Redis.
      def self.call : Nil
        redis = ::Redis::Client.new(URI.parse(Facet::Config.instance.event.url))
        begin
          removed = Facet::MetricsCollectors::ActiveAccounts.trim(redis)
          Log.debug { "Active-account metrics trim removed #{removed} member(s)" }
        ensure
          redis.close
        end
      rescue ex : Exception
        Log.error { "Active-account metrics trim failed: #{ex.message}" }
        raise ex
      end
    end
  end
end
