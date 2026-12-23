# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe PeriodType do
      subject = PeriodType.new

      it "has type_name 'period'" do
        subject.type_name.should eq("period")
      end

      describe "#validate" do
        it "checks datetime range input by case and degrades truncated bounds" do
          # checks datetime range input by case
          # passes for a valid {start, end} object with ISO 8601 datetimes
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"2026-01-01T00:00:00Z","end":"2026-02-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.should be_empty

          # passes with timezone offsets in the datetimes
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"2026-01-01T00:00:00+02:00","end":"2026-02-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.should be_empty

          # rejects non-object values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("2026-01-01"), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([{"tenure", "must be an object with 'start' and 'end' (ISO 8601 datetimes)", "invalid_type"}])

          # rejects an object missing 'end'
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"2026-01-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([{"tenure", "must specify both 'start' and 'end'", "required"}])

          # rejects an object where start >= end (exclusive upper bound)
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"2026-02-01T00:00:00Z","end":"2026-01-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([{"tenure", "start must be strictly before end (period bounds are '[)' — exclusive upper)", "out_of_range"}])

          # rejects equal start and end (exclusive upper bound)
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"2026-01-01T00:00:00Z","end":"2026-01-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([{"tenure", "start must be strictly before end (period bounds are '[)' — exclusive upper)", "out_of_range"}])

          # rejects plain date strings for the bounds (period requires a time)
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"2026-01-01","end":"2026-02-01"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([
            {"tenure.start", "must include a time component (use datetime, not date, for period bounds): '2026-01-01'", "invalid_format"},
            {"tenure.end", "must include a time component (use datetime, not date, for period bounds): '2026-02-01'", "invalid_format"},
          ])

          # rejects an invalid ISO 8601 datetime in start
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":"not-a-date","end":"2026-02-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([{"tenure.start", "is not a valid ISO 8601 datetime: 'not-a-date'", "invalid_format"}])

          # rejects integer values for start
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"start":42,"end":"2026-02-01T00:00:00Z"})), FieldDefinition.new(type: PeriodType.new), "tenure", errors)
          errors.map { |error| {error.field || "<nil>", error.message, error.code || "<nil>"} }.should eq([{"tenure.start", "must be a string (ISO 8601 datetime)", "invalid_type"}])

          # rejects a truncated YYYY-MM bound with a validation error (no crash)
          # `Time.parse_iso8601` raises IndexError on `YYYY-MM`; the bound
          # must degrade to the normal validation error, never a 500.
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: PeriodType.new)
          value = JSON.parse(%({"start":"2026-01","end":"2026-06"}))
          subject.validate(value, fd, "tenure", errors)
          errors.size.should eq(2)
          errors.any? { |e| e.field == "tenure.start" && e.message.includes?("not a valid ISO 8601 datetime") }.should be_true
          errors.any? { |e| e.field == "tenure.end" && e.message.includes?("not a valid ISO 8601 datetime") }.should be_true
        end
      end

      describe "#normalize" do
        it "canonicalizes each range by case" do
          # returns the value unchanged for a non-object
          result = subject.normalize(JSON::Any.new("2026-01-01"), FieldDefinition.new(type: PeriodType.new))
          result.should eq(JSON::Any.new("2026-01-01"))

          # returns the value unchanged when 'start' or 'end' is missing
          value = JSON.parse(%({"start":"2026-01-01T00:00:00Z"}))
          result = subject.normalize(value, FieldDefinition.new(type: PeriodType.new))
          result.should eq(value)

          # returns the value unchanged when a bound is unparseable
          value = JSON.parse(%({"start":"not-a-date","end":"2026-02-01T00:00:00Z"}))
          result = subject.normalize(value, FieldDefinition.new(type: PeriodType.new))
          result.should eq(value)

          # returns the value unchanged when a bound is a truncated YYYY-MM string
          # The normalize pass skips the unparseable bound; `validate` then
          # surfaces the normal ISO 8601 error.
          value = JSON.parse(%({"start":"2026-01","end":"2026-06"}))
          result = subject.normalize(value, FieldDefinition.new(type: PeriodType.new))
          result.should eq(value)

          # normalizes both bounds to UTC RFC‑3339
          result = subject.normalize(JSON.parse(%({"start":"2026-01-01T00:00:00+02:00","end":"2026-02-01T00:00:00-05:00"})), FieldDefinition.new(type: PeriodType.new))
          result.should eq(JSON.parse(%({"start":"2025-12-31T22:00:00Z","end":"2026-02-01T05:00:00Z"})))

          # leaves already‑UTC bounds untouched
          value = JSON.parse(%({"start":"2026-01-01T00:00:00Z","end":"2026-02-01T00:00:00Z"}))
          result = subject.normalize(value, FieldDefinition.new(type: PeriodType.new))
          result.should eq(value)

          # preserves other keys in the object
          value = JSON.parse(%({"start":"2026-01-01T00:00:00Z","end":"2026-02-01T00:00:00Z","label":"Q1"}))
          result = subject.normalize(value, FieldDefinition.new(type: PeriodType.new))
          result.should eq(value)
        end
      end

      describe "#validate_definition" do
        it "checks allowed and rejected capabilities" do
          # passes for allowed capabilities
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(
            type: PeriodType.new,
            filters: [FilterCapability::Equality, FilterCapability::Interval],
          )
          subject.validate_definition(fd, "tenure", errors)
          errors.should be_empty

          # rejects the 'comparison' capability
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(
            type: PeriodType.new,
            filters: [FilterCapability::Comparison],
          )
          subject.validate_definition(fd, "tenure", errors)
          errors.any?(&.message.includes?("comparison")).should be_true

          # rejects 'text_search', 'membership', 'currency'
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(
            type: PeriodType.new,
            filters: [FilterCapability::TextSearch, FilterCapability::Membership, FilterCapability::Currency],
          )
          subject.validate_definition(fd, "tenure", errors)
          errors.size.should eq(3)

          # passes when no filters are declared
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: PeriodType.new)
          subject.validate_definition(fd, "tenure", errors)
          errors.should be_empty
        end
      end

      describe ".allowed_capabilities" do
        it "lists equality and interval" do
          caps = PeriodType.allowed_capabilities
          caps.should contain(FilterCapability::Equality)
          caps.should contain(FilterCapability::Interval)
          caps.size.should eq(2)
        end
      end
    end
  end
end
