# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/util/retry"

# A custom error type used to test custom exception filtering.
class RetrySpecCustomError < RuntimeError; end

describe Facet::Util::Retry do
  # ── Happy path ──────────────────────────────────────────────────────

  describe ".with_retry" do
    it "retries exceptions and honours attempt limits and exception filtering" do
      # returns the block value on success
      result = Facet::Util::Retry.with_retry { 42 }
      result.should eq(42)

      # passes through the block value after one failure then success
      attempt = 0
      result2 = Facet::Util::Retry.with_retry(max_attempts: 3, base_delay: 0.001) do
        attempt += 1
        raise "fail" if attempt == 1
        "ok"
      end
      result2.should eq("ok")

      # retries on Exception (default) until success
      attempt = 0
      Facet::Util::Retry.with_retry(max_attempts: 3, base_delay: 0.001) do
        attempt += 1
        raise "transient" if attempt < 3
        attempt
      end.should eq(3)

      # raises after max_attempts exceeded
      expect_raises(Exception, "boom") do
        Facet::Util::Retry.with_retry(max_attempts: 2, base_delay: 0.001) do
          raise "boom"
        end
      end

      # only rescues the specified exception type
      expect_raises(RetrySpecCustomError) do
        Facet::Util::Retry.with_retry(max_attempts: 3, base_delay: 0.001, exception: RetrySpecCustomError) do
          raise RetrySpecCustomError.new("custom")
        end
      end

      # does not rescue exceptions not matching the specified type
      expect_raises(ArgumentError) do
        Facet::Util::Retry.with_retry(max_attempts: 3, base_delay: 0.001, exception: RuntimeError) do
          raise ArgumentError.new("wrong type")
        end
      end

      # retries on RuntimeError when specified as the exception type
      attempt = 0
      Facet::Util::Retry.with_retry(max_attempts: 3, base_delay: 0.001, exception: RuntimeError) do
        attempt += 1
        raise RuntimeError.new("transient") if attempt < 3
        attempt
      end.should eq(3)

      # uses default max_attempts (5)
      attempt = 0
      expect_raises(Exception, "always fail") do
        Facet::Util::Retry.with_retry(base_delay: 0.001) do
          attempt += 1
          raise "always fail"
        end
      end
      attempt.should eq(5)

      # uses default exception type (Exception)
      expect_raises(Exception, "default exception") do
        Facet::Util::Retry.with_retry(max_attempts: 2, base_delay: 0.001) do
          raise "default exception"
        end
      end

      # does not retry for exceptions outside the rescued type
      expect_raises(ArgumentError) do
        Facet::Util::Retry.with_retry(max_attempts: 2, base_delay: 0.001, exception: RuntimeError) do
          raise ArgumentError.new("not a RuntimeError")
        end
      end

      # works with max_attempts = 1 (no retry)
      expect_raises(Exception, "no retry") do
        Facet::Util::Retry.with_retry(max_attempts: 1, base_delay: 0.001) do
          raise "no retry"
        end
      end
    end
  end
end
