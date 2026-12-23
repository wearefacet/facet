# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe AnyType do
      subject = AnyType.new

      it "has type_name 'any'" do
        subject.type_name.should eq("any")
      end

      describe "#validate" do
        fd = FieldDefinition.new(type: AnyType.new)

        it "accepts each JSON value by case" do
          # passes for string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("hello"), fd, "data", errors)
          errors.should be_empty

          # passes for integer values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(42_i64), fd, "data", errors)
          errors.should be_empty

          # passes for boolean values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(true), fd, "data", errors)
          errors.should be_empty

          # passes for null values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(nil), fd, "data", errors)
          errors.should be_empty

          # passes for array values
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%([1, 2, 3])), fd, "data", errors)
          errors.should be_empty

          # passes for object values
          errors = [] of Facet::ValidationError
          subject.validate(JSON.parse(%({"key": "val"})), fd, "data", errors)
          errors.should be_empty
        end
      end

      describe "#validate_definition" do
        it "adds no errors" do
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: AnyType.new)
          subject.validate_definition(fd, "test", errors)
          errors.should be_empty
        end
      end
    end
  end
end
