# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "mutex"

module Facet
  # A small counting semaphore for the write limiter's concurrency cap.
  #
  # Crystal 1.22 ships no stdlib semaphore, so this is a fiber-friendly
  # counting lock: `wait` blocks the fiber on a channel when no permit is
  # free, `signal` releases one. Permits are handed out in FIFO order via
  # the channel. `available` reports the free count for the gauge.
  class CountingSemaphore
    @capacity : Int32
    @mutex : Mutex
    @permits : Int32
    @waiters : Int32
    @wake : Channel(Nil)

    def initialize(@capacity : Int32)
      @mutex = Mutex.new
      @permits = @capacity
      @waiters = 0
      @wake = Channel(Nil).new
    end

    def wait : Nil
      granted = @mutex.synchronize do
        if @permits > 0
          @permits -= 1
          true
        else
          @waiters += 1
          false
        end
      end
      @wake.receive unless granted
    end

    def signal : Nil
      hand_off = @mutex.synchronize do
        if @waiters > 0
          @waiters -= 1
          true
        elsif @permits < @capacity
          @permits += 1
          false
        else
          false
        end
      end
      @wake.send(nil) if hand_off
    end

    def available : Int32
      @mutex.synchronize { @permits }
    end
  end

  # The class of a write request, carried in the fiber context.
  #
  # - `Interactive` — UI/user requests. Pays the entry fee and is refused
  #   with `WriteThrottled` when the wait exceeds the configured budget.
  # - `Bulk` — imports, batch API endpoints, assistant batch edits,
  #   scripted and background jobs. Pays the entry fee and paces itself by
  #   sleeping, with no upper bound.
  # - `System` — migrations, compaction, retention sweeps, admin repair.
  #   Never throttled and never counted against the concurrency cap.
  enum WriteClass
    Interactive
    Bulk
    System

    # The stable label used by the metrics series and the boot log.
    def label : String
      case self
      in .interactive? then "interactive"
      in .bulk?        then "bulk"
      in .system?      then "system"
      end
    end
  end

  # Raised when an interactive request cannot enter a read-write
  # transaction within `max_wait`. `JsonErrorHandler` maps it to HTTP 429
  # with a `Retry-After` header. It is a plain exception (not a
  # `ServiceError` value) because it is raised before any transaction
  # opens, from the checkout wrapper.
  class WriteThrottled < ::Exception
    # Seconds the caller should wait before retrying.
    getter retry_after : Float64

    def initialize(@retry_after : Float64)
      super("Write capacity exhausted — retry after #{@retry_after.round(3)}s")
    end

    # Whole seconds for the `Retry-After` header (rounded up).
    def retry_after_s : Int32
      @retry_after.ceil.to_i.clamp(1, Int32::MAX)
    end
  end

  # Per-instance write limiter: a GCRA rate limiter per class plus an
  # optional concurrency cap on read-write transactions in flight.
  #
  # ## Placement
  #
  # Throttling happens when a read-write connection is checked out (the
  # "entry fee") and the real cost is settled at commit: `mutation_count - 1`
  # extra tokens are charged without blocking, so the bucket may go into
  # debt and delay the *next* checkout. See `Database.with_pinned` and
  # `Database.leave_transaction`.
  #
  # ## Disabled by default
  #
  # When every rate is `0` the process installs no limiter at all
  # (`Facet::WriteLimiter.limiter_for` returns `nil`) and the checkout
  # wrapper short-circuits. The disabled path allocates, locks and sleeps
  # nothing.
  #
  # ## GCRA
  #
  # Generic Cell Rate Algorithm. State is the theoretical arrival time
  # (`@tat`) in monotonic seconds. A token is admitted when the bucket is
  # not over its tolerance; `reserve` returns the wait without mutating
  # when admission is refused, so a caller that gives up (interactive over
  # its budget) does not consume budget it will not use.
  module WriteLimiter
    # One GCRA bucket. Thread-safe. `rate` is in tokens per second,
    # `burst` is the tolerance in tokens.
    class Bucket
      # Injected clock, monotonic seconds. Tests substitute a fake.
      alias Clock = -> Float64

      getter interval : Float64
      getter tolerance : Float64
      getter rate : Float64
      getter burst : Int32

      @tat : Float64
      @mutex : Mutex
      @clock : Clock

      def initialize(@rate : Float64, @burst : Int32, @clock : Clock = WriteLimiter.monotonic)
        @interval = 1.0 / @rate
        # `burst` tokens must fit at once: the tolerance is `burst - 1`
        # intervals, so the Nth admission within a burst does not wait but
        # the (burst + 1)th does.
        @tolerance = @interval * {burst - 1, 0}.max
        @tat = 0.0
        @mutex = Mutex.new
      end

      # Returns `0.0` and advances the bucket when `cost` tokens are
      # admitted, otherwise returns the wait in seconds without changing
      # state.
      def reserve(cost : Float64 = 1.0) : Float64
        @mutex.synchronize do
          now = @clock.call
          earliest = @tat - @tolerance
          if now >= earliest
            # Admitted: the new TAT is the greater of "now" and the old TAT.
            @tat = (now > @tat ? now : @tat) + @interval * cost
            0.0
          else
            earliest - now
          end
        end
      end

      # Non-blocking charge: advances the bucket by `cost` tokens even when
      # that puts it into debt (delaying the next checkout). Used at commit
      # to settle the real cost of a transaction.
      def charge(cost : Float64) : Nil
        return if cost <= 0.0
        @mutex.synchronize do
          now = @clock.call
          base = now > @tat ? now : @tat
          @tat = base + @interval * cost
        end
      end

      # Current debt in seconds (how far `@tat` sits ahead of now).
      def debt : Float64
        @mutex.synchronize do
          now = @clock.call
          ahead = @tat - now
          ahead > 0.0 ? ahead : 0.0
        end
      end
    end

    # Parsed, validated limiter configuration. Built by `Facet::Config` from
    # the `write_limiter:` YAML section (its keys may be `!env` links to the
    # `FACET_WRITE_*` variables).
    #
    # Defaults are all `0` (disabled), except `max_wait_ms`, which defaults
    # to `2000` only when a rate is set.
    struct Config
      getter rate : Float64
      getter burst : Int32
      getter bulk_rate : Float64
      getter bulk_burst : Int32
      getter max_concurrency : Int32
      getter max_wait_ms : Int32
      getter replicas : Int32

      DEFAULT_MAX_WAIT_MS = 2000

      def initialize(
        @rate : Float64 = 0.0,
        @burst : Int32 = 0,
        @bulk_rate : Float64 = 0.0,
        @bulk_burst : Int32 = 0,
        @max_concurrency : Int32 = 0,
        @max_wait_ms : Int32 = DEFAULT_MAX_WAIT_MS,
        @replicas : Int32 = 1,
      )
      end

      # The effective interactive rate, divided across replicas.
      def effective_rate : Float64
        @rate / @replicas
      end

      # The effective interactive burst. `0` with a positive rate means
      # `max(1, rate * 2)`.
      def effective_burst : Int32
        return @burst if @burst > 0
        return 0 if @rate <= 0.0
        {1, (@rate * 2).to_i}.max
      end

      # The effective bulk rate: its own when set, else the interactive
      # rate (bulk shares the interactive limiter).
      def effective_bulk_rate : Float64
        return @bulk_rate / @replicas if @bulk_rate > 0.0
        effective_rate
      end

      # The effective bulk burst: its own when set, else the interactive
      # burst. `0` with a positive rate means `max(1, rate * 2)`.
      def effective_bulk_burst : Int32
        return @bulk_burst if @bulk_burst > 0
        return 0 if effective_bulk_rate <= 0.0
        {1, (effective_bulk_rate * 2).to_i}.max
      end

      # True when bulk shares the interactive bucket.
      def bulk_shares_interactive? : Bool
        @bulk_rate <= 0.0 && @rate > 0.0
      end

      # True when no rate is configured — nothing is enforced.
      def disabled? : Bool
        effective_rate <= 0.0 && effective_bulk_rate <= 0.0
      end

      # True when a rate is configured (so the semaphore and max_wait apply).
      def any_rate? : Bool
        !disabled?
      end

      def max_wait_s : Float64
        @max_wait_ms / 1000.0
      end

      # Validates ranges at config load time. A bad value stops the boot.
      def validate! : Nil
        raise "write_limiter.rate must be >= 0 (got #{@rate})" if @rate < 0.0
        raise "write_limiter.burst must be >= 0 (got #{@burst})" if @burst < 0
        raise "write_limiter.bulk_rate must be >= 0 (got #{@bulk_rate})" if @bulk_rate < 0.0
        raise "write_limiter.bulk_burst must be >= 0 (got #{@bulk_burst})" if @bulk_burst < 0
        raise "write_limiter.max_concurrency must be >= 0 (got #{@max_concurrency})" if @max_concurrency < 0
        raise "write_limiter.max_wait_ms must be >= 0 (got #{@max_wait_ms})" if @max_wait_ms < 0
        raise "write_limiter.replicas must be >= 1 (got #{@replicas})" if @replicas < 1
      end

      # The one-line boot summary.
      def describe : String
        return "write_limiter: disabled" if disabled?
        parts = [] of String
        parts << "interactive=#{format_rate(effective_rate)}/s burst=#{effective_burst}"
        if bulk_shares_interactive?
          parts << "bulk=shares-interactive"
        else
          parts << "bulk=#{format_rate(effective_bulk_rate)}/s burst=#{effective_bulk_burst}"
        end
        parts << "max_concurrency=#{@max_concurrency > 0 ? @max_concurrency.to_s : "unlimited"}"
        parts << "max_wait=#{@max_wait_ms}ms"
        parts << "replicas=#{@replicas}"
        "write_limiter: #{parts.join(" ")}"
      end

      private def format_rate(value : Float64) : String
        value == value.trunc ? value.trunc.to_i64.to_s : value.round(2).to_s
      end
    end

    # The monotonic clock in seconds — the default for every bucket.
    # A monotonic-seconds clock: the span since process boot. `Time::Instant`
    # has no total-seconds accessor, so the origin is captured once and each
    # tick subtracts it.
    ORIGIN = Time.instant

    def self.monotonic : Bucket::Clock
      -> { (Time.instant - ORIGIN).total_seconds }
    end

    # ── Process singleton ───────────────────────────────────────────────

    class State
      getter interactive : Bucket?
      getter bulk : Bucket?
      getter concurrency : CountingSemaphore?

      def initialize(@interactive : Bucket?, @bulk : Bucket?, @concurrency : CountingSemaphore?)
      end
    end

    @@state : State?
    @@config : Config?

    # Installs the limiter from the given config. A disabled config installs
    # no buckets — the checkout wrapper then short-circuits. `clock` is the
    # GCRA clock; production passes the monotonic default, specs pass a fake.
    def self.configure(config : Config, clock : Bucket::Clock = monotonic) : Nil
      config.validate!
      @@config = config
      @@state = if config.disabled?
                  nil
                else
                  interactive = if config.effective_rate > 0.0
                                  Bucket.new(config.effective_rate, config.effective_burst, clock)
                                end
                  bulk = if config.effective_bulk_rate > 0.0
                           if config.bulk_shares_interactive?
                             interactive
                           else
                             Bucket.new(config.effective_bulk_rate, config.effective_bulk_burst, clock)
                           end
                         end
                  concurrency = config.max_concurrency > 0 ? CountingSemaphore.new(config.max_concurrency) : nil
                  State.new(interactive, bulk, concurrency)
                end
    end

    # Clears the limiter (spec support).
    def self.reset : Nil
      @@state = nil
      @@config = nil
    end

    def self.config : Config?
      @@config
    end

    # True when a limiter is installed.
    def self.enabled? : Bool
      !@@state.nil?
    end

    # The bucket for a class, or `nil` when the class is not throttled
    # (`System`) or the limiter is disabled.
    def self.bucket_for(write_class : WriteClass) : Bucket?
      return nil if write_class.system?
      state = @@state
      return nil if state.nil?
      write_class.bulk? ? state.bulk : state.interactive
    end

    # The concurrency semaphore, or `nil` when uncapped or disabled.
    def self.concurrency : CountingSemaphore?
      @@state.try(&.concurrency)
    end
  end
end
