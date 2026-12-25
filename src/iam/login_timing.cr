# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module IAM
    # Timing equalizer for the unknown-email login path.
    #
    # An unknown email must cost the same wall time as a wrong password, or
    # the response time becomes an account-existence oracle. Burning a real
    # bcrypt comparison closes the oracle but lets an unauthenticated client
    # exhaust CPU with random emails. This module instead sleeps for a
    # duration calibrated to the observed bcrypt verify cost — no CPU burn,
    # the same timing.
    #
    # The average is process-local and updated on every real password verify
    # (`record_verify`). Until the first measurement lands, `DEFAULT_DELAY`
    # stands. The sleep jitters ±5 % so the fixed delay itself is not a
    # fingerprint.
    module LoginTiming
      # Fallback delay before any bcrypt verify has been measured.
      DEFAULT_DELAY = 200.milliseconds

      # Jitter fraction applied to the delay (±5 %).
      JITTER = 0.05

      @@average_ns : Int64 = DEFAULT_DELAY.total_nanoseconds.to_i64
      @@samples : Int64 = 0

      # Records the wall time of one real bcrypt verify and folds it into the
      # running average.
      def self.record_verify(duration : Time::Span) : Nil
        ns = duration.total_nanoseconds.to_i64
        return if ns <= 0
        @@average_ns = (@@average_ns * @@samples + ns) // (@@samples + 1)
        @@samples += 1
      end

      # Sleeps for the calibrated bcrypt-equivalent delay, jittered ±5 %.
      def self.sleep_like_verify : Nil
        base = @@average_ns
        span = base + (base * JITTER * (rand * 2 - 1)).to_i64
        sleep(Time::Span.new(nanoseconds: span)) if span > 0
      end

      # The current average verify duration (diagnostic / test seam).
      def self.average : Time::Span
        Time::Span.new(nanoseconds: @@average_ns)
      end

      # Test seam: resets the running average to the default.
      def self.reset! : Nil
        @@average_ns = DEFAULT_DELAY.total_nanoseconds.to_i64
        @@samples = 0
      end
    end
  end
end
