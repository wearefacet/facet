# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "redis"
require "../iam/redis_session"
require "../iam/enroll_token"

module Facet
  module Cron
    # Removes stale IDs from the IAM secondary-index sets. A stale ID names a
    # session or enroll token whose primary Redis key is absent. Live members
    # stay in place, and the pass never deletes a whole set.
    class IamRedisIndexReconcile
      Log = ::Log.for("facet.cron.iam_redis_index_reconcile")

      TASK_ID = "iam.redis_index_reconcile"
      CRON    = "0 * * * *"

      # Runs one pass against the configured Redis.
      def self.call : Nil
        redis = Facet::IAM::RedisSession.redis
        begin
          removed = reconcile(redis)
          Log.info { "IAM Redis index reconcile removed #{removed} stale ID(s)" } if removed > 0
        ensure
          redis.close
        end
      rescue ex : Exception
        Log.error { "IAM Redis index reconcile failed: #{ex.message}" }
        raise ex
      end

      # Reconciles every known account, app, and enroll index set. SCAN keeps
      # key discovery incremental. Each Lua script atomically checks and removes
      # the members returned by one SSCAN. COUNT is not a member or time limit.
      def self.reconcile(redis : ::Redis::Client) : Int32
        removed = 0
        index_prefixes.each do |set_prefix, primary_prefix|
          redis.scan_each(match: "#{set_prefix}*") do |set_key|
            removed += Facet::Redis::Script.reconcile_set(redis, set_key, primary_prefix)
          end
        end
        removed
      end

      private def self.index_prefixes : Array(Tuple(String, String))
        [
          {Facet::IAM::RedisSession::ACCOUNT_SESSIONS_PREFIX, Facet::IAM::RedisSession::SESSION_PREFIX},
          {Facet::IAM::RedisSession::APP_SESSIONS_PREFIX, Facet::IAM::RedisSession::SESSION_PREFIX},
          {Facet::IAM::EnrollToken::ENROLL_ACCOUNT_PREFIX, Facet::IAM::EnrollToken::ENROLL_PREFIX},
        ]
      end
    end
  end
end
