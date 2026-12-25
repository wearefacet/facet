# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/util/time_helper"

describe Facet::Util::TimeHelper do
  describe ".to_utc_rfc3339" do
    it "normalizes, validates and rejects ISO-8601 values" do
      # normalizes a UTC ISO-8601 value to itself
      Facet::Util::TimeHelper.to_utc_rfc3339("2025-01-15T10:30:00Z").should eq("2025-01-15T10:30:00Z")

      # normalizes a positive timezone offset to UTC
      Facet::Util::TimeHelper.to_utc_rfc3339("2025-01-15T10:30:00+02:00").should eq("2025-01-15T08:30:00Z")

      # normalizes a negative timezone offset to UTC
      Facet::Util::TimeHelper.to_utc_rfc3339("2025-01-15T10:30:00-05:00").should eq("2025-01-15T15:30:00Z")

      # drops fractional seconds in the canonical form
      Facet::Util::TimeHelper.to_utc_rfc3339("2025-01-15T10:30:00.123Z").should eq("2025-01-15T10:30:00Z")

      # returns nil for invalid ISO-8601 values
      # Parse errors must degrade to nil so the caller answers 422, never 500.

      # returns nil for an unparseable string
      Facet::Util::TimeHelper.to_utc_rfc3339("not-a-date").should be_nil

      # returns nil for a tz-naive datetime (Crystal rejects these)
      Facet::Util::TimeHelper.to_utc_rfc3339("2025-01-15T10:30:00").should be_nil

      # returns nil for an ISO-shaped but out-of-range value (ArgumentError)
      Facet::Util::TimeHelper.to_utc_rfc3339("2026-13-45T99:99:99Z").should be_nil
      Facet::Util::TimeHelper.to_utc_rfc3339("2026-02-30T00:00:00Z").should be_nil
      Facet::Util::TimeHelper.to_utc_rfc3339("2026-01-01T25:00:00Z").should be_nil
      Facet::Util::TimeHelper.to_utc_rfc3339("2026-01-01T23:60:00Z").should be_nil

      # returns nil for a truncated partial-ISO value (IndexError)
      Facet::Util::TimeHelper.to_utc_rfc3339("2026").should be_nil
      Facet::Util::TimeHelper.to_utc_rfc3339("2026-01").should be_nil
      Facet::Util::TimeHelper.to_utc_rfc3339("2026-01-01T").should be_nil
    end
  end

  # `m` is a minute and `mo` a month — the grammar's one collision point.
  describe ".relative?" do
    it "classifies signed, unit, component, and malformed values" do
      # accepts a signed value and a bare positive value
      Facet::Util::TimeHelper.relative?("-7d").should be_true
      Facet::Util::TimeHelper.relative?("+7d").should be_true
      Facet::Util::TimeHelper.relative?("7d").should be_true

      # accepts every unit
      Facet::Util::TimeHelper.relative?("-1y").should be_true
      Facet::Util::TimeHelper.relative?("-1mo").should be_true
      Facet::Util::TimeHelper.relative?("-1w").should be_true
      Facet::Util::TimeHelper.relative?("-1d").should be_true
      Facet::Util::TimeHelper.relative?("-1h").should be_true
      Facet::Util::TimeHelper.relative?("-1m").should be_true
      Facet::Util::TimeHelper.relative?("-1s").should be_true

      # accepts several components in one value
      Facet::Util::TimeHelper.relative?("-1y2mo3w4d5h6m7s").should be_true

      # rejects an unknown unit, a broken component and a bare number
      Facet::Util::TimeHelper.relative?("-1x").should be_false
      Facet::Util::TimeHelper.relative?("-1mo1").should be_false
      Facet::Util::TimeHelper.relative?("-7").should be_false
      Facet::Util::TimeHelper.relative?("2026-01-01").should be_false
    end
  end

  describe ".relative_has_time_unit?" do
    it "identifies clock and calendar units" do
      # is true for h, m and s
      Facet::Util::TimeHelper.relative_has_time_unit?("-1h").should be_true
      Facet::Util::TimeHelper.relative_has_time_unit?("-1m").should be_true
      Facet::Util::TimeHelper.relative_has_time_unit?("-1s").should be_true

      # is false for calendar units only
      Facet::Util::TimeHelper.relative_has_time_unit?("-1y2mo3w4d").should be_false
    end
  end

  describe ".parse_relative" do
    it "parses relative values and raises on invalid grammar" do
      # applies the leading sign to every component
      parsed = Facet::Util::TimeHelper.parse_relative("-1mo6d")
      parsed.size.should eq(2)
      parsed[0].should eq(Facet::Util::TimeHelper::RelativeComponent.new(-1, :month))
      parsed[1].should eq(Facet::Util::TimeHelper::RelativeComponent.new(-6, :day))

      # treats no sign as a future shift
      parsed = Facet::Util::TimeHelper.parse_relative("1d")
      parsed.size.should eq(1)
      parsed[0].should eq(Facet::Util::TimeHelper::RelativeComponent.new(1, :day))

      # reads m as a minute and mo as a month
      parsed = Facet::Util::TimeHelper.parse_relative("-5m")
      parsed.size.should eq(1)
      parsed[0].should eq(Facet::Util::TimeHelper::RelativeComponent.new(-5, :minute))
      parsed = Facet::Util::TimeHelper.parse_relative("-5mo")
      parsed.size.should eq(1)
      parsed[0].should eq(Facet::Util::TimeHelper::RelativeComponent.new(-5, :month))

      # raises on a value outside the grammar
      expect_raises(Facet::Util::TimeHelper::RelativeDateError) do
        Facet::Util::TimeHelper.parse_relative("-1x")
      end
    end
  end

  describe ".apply_relative" do
    it "applies calendar steps, clamps, and fixed units" do
      # steps a calendar month back to the same day
      Facet::Util::TimeHelper.apply_relative("-1mo", anchor: Time.utc(2026, 3, 15, 10, 30, 0)).should eq(Time.utc(2026, 2, 15, 10, 30, 0))

      # clamps to the target month's last day
      Facet::Util::TimeHelper.apply_relative("-1mo", anchor: Time.utc(2026, 3, 31)).should eq(Time.utc(2026, 2, 28))
      Facet::Util::TimeHelper.apply_relative("-1mo", anchor: Time.utc(2026, 1, 31)).should eq(Time.utc(2025, 12, 31))

      # clamps a leap day back a year to the 28th
      Facet::Util::TimeHelper.apply_relative("-1y", anchor: Time.utc(2024, 2, 29)).should eq(Time.utc(2023, 2, 28))

      # applies fixed-length units, an unsigned shift, and chained components
      anchor = Time.utc(2026, 3, 15, 10, 30, 0)

      # applies weeks, days, hours, minutes and seconds
      Facet::Util::TimeHelper.apply_relative("-1w", anchor: anchor).should eq(Time.utc(2026, 3, 8, 10, 30, 0))
      Facet::Util::TimeHelper.apply_relative("-1d", anchor: anchor).should eq(Time.utc(2026, 3, 14, 10, 30, 0))
      Facet::Util::TimeHelper.apply_relative("-1h", anchor: anchor).should eq(Time.utc(2026, 3, 15, 9, 30, 0))
      Facet::Util::TimeHelper.apply_relative("-20m", anchor: anchor).should eq(Time.utc(2026, 3, 15, 10, 10, 0))
      Facet::Util::TimeHelper.apply_relative("-30s", anchor: anchor).should eq(Time.utc(2026, 3, 15, 10, 29, 30))

      # applies a future shift without a sign
      Facet::Util::TimeHelper.apply_relative("2d", anchor: anchor).should eq(Time.utc(2026, 3, 17, 10, 30, 0))

      # chains components with the shared sign
      Facet::Util::TimeHelper.apply_relative("-1mo1d", anchor: anchor).should eq(Time.utc(2026, 2, 14, 10, 30, 0))
    end
  end

  describe ".resolve_bound" do
    it "resolves relative and ISO-8601 bounds and rejects bare dates" do
      anchor = Time.utc(2026, 3, 15, 10, 30, 0)

      # resolves a relative value against the anchor
      Facet::Util::TimeHelper.resolve_bound("-7d", anchor: anchor).should eq("2026-03-08T10:30:00Z")

      # normalizes an ISO-8601 value
      Facet::Util::TimeHelper.resolve_bound("2025-01-15T10:30:00+02:00", anchor: anchor).should eq("2025-01-15T08:30:00Z")

      # returns nil for a value that is neither
      Facet::Util::TimeHelper.resolve_bound("garbage").should be_nil

      # returns nil for a bare calendar date (the strict contract)
      Facet::Util::TimeHelper.resolve_bound("2026-03-08").should be_nil
    end
  end

  describe ".resolve_bound_with_date" do
    it "resolves calendar dates, ISO values, and rejects out-of-range" do
      anchor = Time.utc(2026, 3, 15, 10, 30, 0)

      # `server_zone` is UTC today, so the date-only instant is UTC midnight.

      # resolves a bare calendar date to midnight in the server zone
      Facet::Util::TimeHelper.resolve_bound_with_date("2026-03-08", anchor: anchor).should eq("2026-03-08T00:00:00Z")

      # delegates an ISO-8601 value to resolve_bound
      Facet::Util::TimeHelper.resolve_bound_with_date("2025-01-15T10:30:00+02:00", anchor: anchor).should eq("2025-01-15T08:30:00Z")

      # delegates a relative value to resolve_bound
      Facet::Util::TimeHelper.resolve_bound_with_date("-7d", anchor: anchor).should eq("2026-03-08T10:30:00Z")

      # returns nil for out-of-range calendar and datetime values
      # returns nil for an out-of-range calendar date
      Facet::Util::TimeHelper.resolve_bound_with_date("2026-02-30").should be_nil

      # returns nil for an ISO-shaped but out-of-range datetime
      Facet::Util::TimeHelper.resolve_bound_with_date("2026-01-01T25:00:00Z").should be_nil
    end
  end

  describe ".server_zone" do
    it "is UTC" do
      Facet::Util::TimeHelper.server_zone.should eq(Time::Location::UTC)
    end
  end

  describe ".date_only?" do
    it "parses valid calendar dates and rejects invalid ones" do
      Facet::Util::TimeHelper.date_only?("2024-02-29").should eq({2024, 2, 29})

      # rejects invalid calendar date shapes and days
      # rejects a day the month does not hold
      Facet::Util::TimeHelper.date_only?("2026-02-29").should be_nil

      # rejects a full datetime and a bare year
      Facet::Util::TimeHelper.date_only?("2026-02-28T00:00:00Z").should be_nil
      Facet::Util::TimeHelper.date_only?("2026-02").should be_nil
    end
  end

  describe ".day_edge" do
    it "moves to UTC day boundaries" do
      # moves to the start of the UTC day
      Facet::Util::TimeHelper.day_edge("2026-03-08T10:30:00Z", :start).should eq("2026-03-08T00:00:00Z")

      # moves to the last second of the UTC day
      Facet::Util::TimeHelper.day_edge("2026-03-08T10:30:00Z", :end).should eq("2026-03-08T23:59:59Z")
    end
  end
end
