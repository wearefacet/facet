# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe DatetimeType do
      subject = DatetimeType.new

      it "has type_name 'datetime'" do
        subject.type_name.should eq("datetime")
      end

      describe "#validate" do
        it "checks ISO 8601 input by case" do
          # passes for valid ISO 8601 datetime
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("2025-01-15T10:30:00Z"), FieldDefinition.new(type: DatetimeType.new), "created", errors)
          errors.should be_empty

          # passes for ISO 8601 with timezone offset
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("2025-01-15T10:30:00+02:00"), FieldDefinition.new(type: DatetimeType.new), "created", errors)
          errors.should be_empty

          # passes for ISO 8601 with fractional seconds
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("2025-01-15T10:30:00.123Z"), FieldDefinition.new(type: DatetimeType.new), "created", errors)
          errors.should be_empty

          # rejects non-string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(42), FieldDefinition.new(type: DatetimeType.new), "created", errors)
          errors.map(&.message).should eq(["must be a string (ISO 8601 datetime)"])

          # rejects invalid datetime strings
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("not-a-date"), FieldDefinition.new(type: DatetimeType.new), "created", errors)
          errors.first.message.should contain("not a valid ISO 8601 datetime")

          # rejects strings with no time component
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("2025-01-15"), FieldDefinition.new(type: DatetimeType.new), "created", errors)
          errors.first.message.should contain("not a valid ISO 8601 datetime")
        end

        it "rejects a truncated YYYY-MM value with a validation error (no crash)" do
          # `Time.parse_iso8601` raises IndexError on `YYYY-MM`; the value
          # must degrade to the normal validation error, never a 500.
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: DatetimeType.new)
          subject.validate(JSON::Any.new("2026-01"), fd, "created", errors)
          errors.first.message.should contain("not a valid ISO 8601 datetime")
        end
      end

      describe "#normalize" do
        it "canonicalizes each input by case" do
          # returns the value unchanged for a non-string
          # `validate` still surfaces the original error message.
          result = subject.normalize(JSON::Any.new(42), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new(42))

          # returns the value unchanged for an unparseable string
          result = subject.normalize(JSON::Any.new("not-a-date"), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new("not-a-date"))

          # returns the value unchanged for a truncated YYYY-MM string
          # The normalize pass skips the unparseable value; `validate` then
          # surfaces the normal ISO 8601 error.
          result = subject.normalize(JSON::Any.new("2026-01"), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new("2026-01"))

          # leaves a UTC ISO‑8601 value as UTC RFC‑3339
          result = subject.normalize(JSON::Any.new("2025-01-15T10:30:00Z"), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new("2025-01-15T10:30:00Z"))

          # normalizes a timezone offset to UTC RFC‑3339
          result = subject.normalize(JSON::Any.new("2025-01-15T10:30:00+02:00"), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new("2025-01-15T08:30:00Z"))

          # normalizes a negative timezone offset to UTC RFC‑3339
          result = subject.normalize(JSON::Any.new("2025-01-15T10:30:00-05:00"), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new("2025-01-15T15:30:00Z"))

          # drops fractional seconds in the canonical form
          result = subject.normalize(JSON::Any.new("2025-01-15T10:30:00.123Z"), FieldDefinition.new(type: DatetimeType.new))
          result.should eq(JSON::Any.new("2025-01-15T10:30:00Z"))
        end
      end

      describe "#validate_definition" do
        it "adds no errors" do
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: DatetimeType.new)
          subject.validate_definition(fd, "test", errors)
          errors.should be_empty
        end
      end
    end
  end
end
