# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe BooleanType do
      subject = BooleanType.new

      it "has type_name 'boolean'" do
        subject.type_name.should eq("boolean")
      end

      describe "#validate" do
        fd = FieldDefinition.new(type: BooleanType.new)

        it "checks each boolean input by case" do
          # passes for true
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(true), fd, "active", errors)
          errors.should be_empty

          # passes for false
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(false), fd, "active", errors)
          errors.should be_empty

          # rejects integer values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(1), fd, "active", errors)
          errors.map(&.message).should eq(["must be a boolean"])

          # rejects string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("true"), fd, "active", errors)
          errors.map(&.message).should eq(["must be a boolean"])

          # rejects null values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(nil), fd, "active", errors)
          errors.map(&.message).should eq(["must be a boolean"])
        end
      end

      describe "#validate_definition" do
        it "adds no errors" do
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: BooleanType.new)
          subject.validate_definition(fd, "test", errors)
          errors.should be_empty
        end
      end
    end
  end
end
