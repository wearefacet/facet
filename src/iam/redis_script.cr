# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "redis"
require "./redis"

module Facet
  module Redis
    # Small Redis scripts shared by the IAM, OAuth, and artifact stores.
    # Each write script handles one key. Callers keep related keys in their
    # own scripts when those keys must change together.
    module Script
      # Writes every hash field and sets the key TTL in one atomic step.
      # ARGV contains the TTL, then field/value pairs.
      HASH_WRITE_WITH_TTL_LUA = <<-LUA
        local ttl = tonumber(ARGV[1])
        if ttl == nil then
          return redis.error_reply("invalid TTL")
        end
        for i = 2, #ARGV, 2 do
          redis.call("HSET", KEYS[1], ARGV[i], ARGV[i + 1])
        end
        redis.call("EXPIRE", KEYS[1], ttl)
        return 1
      LUA

      # Increments one counter and repairs a missing TTL on every hit.
      # A valid existing TTL is not changed.
      INCR_WITH_TTL_REPAIR_LUA = <<-LUA
        local ttl = tonumber(ARGV[1])
        if ttl == nil then
          return redis.error_reply("invalid TTL")
        end
        local count = redis.call("INCR", KEYS[1])
        if redis.call("TTL", KEYS[1]) == -1 then
          redis.call("EXPIRE", KEYS[1], ttl)
        end
        return count
      LUA

      # SSCAN COUNT batch-size hint. Redis may return more members than this.
      RECONCILE_SET_BATCH_SIZE_HINT = 128

      # Scans and removes one returned batch whose primary keys are absent. ARGV
      # contains the cursor, batch-size hint, and primary-key prefix. The script
      # returns the next cursor and removal count for every IAM index type.
      RECONCILE_SET_LUA = <<-LUA
        local scan = redis.call("SSCAN", KEYS[1], ARGV[1], "COUNT", ARGV[2])
        local removed = 0
        for _, id in ipairs(scan[2]) do
          if redis.call("EXISTS", ARGV[3] .. id) == 0 then
            removed = removed + redis.call("SREM", KEYS[1], id)
          end
        end
        return {scan[1], removed}
      LUA

      # Writes one hash and its TTL without a gap between the two commands.
      def self.write_hash_with_ttl(
        redis : ::Redis::Client,
        key : String,
        ttl : Int32,
        fields : Array(String),
      ) : Nil
        redis.eval(HASH_WRITE_WITH_TTL_LUA, keys: [key], args: [ttl.to_s] + fields)
        nil
      end

      # Increments one counter and repairs its TTL when the TTL is absent.
      def self.increment_with_ttl_repair(
        redis : ::Redis::Client,
        key : String,
        ttl : Int32,
      ) : Int32
        result = redis.eval(INCR_WITH_TTL_REPAIR_LUA, keys: [key], args: [ttl.to_s])
        result.is_a?(Int64) ? result.to_i32 : 0
      end

      # Removes stale IDs from one secondary-index set. Each script scans and
      # cleans every member returned by one SSCAN atomically. The script returns
      # only the next cursor and removal count. COUNT does not hard-cap batch
      # allocation or script execution time. No SMEMBERS or whole-set deletion
      # is used, and the set TTL is not changed.
      def self.reconcile_set(
        redis : ::Redis::Client,
        set_key : String,
        primary_prefix : String,
      ) : Int32
        removed = 0
        cursor = "0"
        batch_size_hint = RECONCILE_SET_BATCH_SIZE_HINT.to_s
        loop do
          response = redis.eval(
            RECONCILE_SET_LUA,
            keys: [set_key],
            args: [cursor, batch_size_hint, primary_prefix],
          ).as(Array)
          cursor = response[0].as(String)
          batch_removed = response[1]
          removed += batch_removed.is_a?(Int64) ? batch_removed.to_i32 : 0
          break if cursor == "0"
        end
        removed
      end
    end
  end
end
