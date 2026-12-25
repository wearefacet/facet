# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe StringType do
      subject = StringType.new

      it "has type_name 'string'" do
        subject.type_name.should eq("string")
      end

      describe "#validate" do
        it "checks scalars, patterns, and length bounds" do
          # checks scalar input by case
          # passes for string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("hello"), FieldDefinition.new(type: StringType.new), "name", errors)
          errors.should be_empty

          # rejects non-string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(42), FieldDefinition.new(type: StringType.new), "name", errors)
          errors.map(&.message).should eq(["must be a string"])

          # rejects boolean values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(true), FieldDefinition.new(type: StringType.new), "active", errors)
          errors.map(&.message).should eq(["must be a string"])

          # rejects array values
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%(["a", "b"])), FieldDefinition.new(type: StringType.new), "tags", errors)
          errors.map(&.message).should eq(["must be a string"])

          # rejects null values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(nil), FieldDefinition.new(type: StringType.new), "name", errors)
          errors.map(&.message).should eq(["must be a string"])

          # validates pattern when present
          fd_with_pattern = FieldDefinition.new(type: StringType.new, pattern: "^[a-z]+$")
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("hello"), fd_with_pattern, "slug", errors)
          errors.should be_empty

          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("Hello123"), fd_with_pattern, "slug", errors)
          errors.map(&.message).should eq(["does not match pattern '^[a-z]+$'"])

          # B-57: min/max are length bounds for text types — declared but
          # inert constraints are the silent-success class.
          # enforces length bounds by case
          # rejects a value shorter than the declared min
          fd_with_min = FieldDefinition.new(type: StringType.new, min: 2)
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("a"), fd_with_min, "code", errors)
          errors.size.should eq(1)
          errors[0].message.should eq("must be at least 2 characters")
          errors[0].code.should eq("out_of_range")
          errors[0].params.should eq({"value" => "a", "min" => "2"})

          # rejects a value longer than the declared max
          fd_with_max = FieldDefinition.new(type: StringType.new, max: 4)
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("abcde"), fd_with_max, "code", errors)
          errors.size.should eq(1)
          errors[0].message.should eq("must be at most 4 characters")
          errors[0].code.should eq("out_of_range")
          errors[0].params.should eq({"value" => "abcde", "max" => "4"})

          fd_bounded = FieldDefinition.new(type: StringType.new, min: 2, max: 4)

          # passes boundary values: minimum
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("ab"), fd_bounded, "code", errors)
          errors.should be_empty

          # passes boundary values: maximum
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("abcd"), fd_bounded, "code", errors)
          errors.should be_empty
        end
      end

      describe "#validate_definition" do
        it "adds no errors" do
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: StringType.new)
          subject.validate_definition(fd, "test", errors)
          errors.should be_empty
        end
      end
    end
  end
end
