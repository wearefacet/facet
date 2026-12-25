# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe DurationType do
      subject = DurationType.new

      it "has type_name 'duration' and is registered under 'duration'" do
        subject.type_name.should eq("duration")
        FieldType.parse("duration").should eq(DurationType.new)
      end

      describe "#validate" do
        fd = FieldDefinition.new(type: DurationType.new)

        it "checks seconds input by case" do
          # passes for non-negative integers
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(3600_i64), fd, "sla", errors)
          errors.should be_empty

          # passes for zero
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(0_i64), fd, "sla", errors)
          errors.should be_empty

          # passes for day-spanning values
          # 2 days = 2 * 86400
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(172_800_i64), fd, "sla", errors)
          errors.should be_empty

          # rejects negative integers
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(-1_i64), fd, "sla", errors)
          errors.size.should eq(1)
          errors.first.code.should eq("out_of_range")

          # rejects float values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(1.5_f64), fd, "sla", errors)
          errors.map(&.code).should eq(["invalid_type"])

          # rejects string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("3600"), fd, "sla", errors)
          errors.map(&.code).should eq(["invalid_type"])

          # rejects boolean values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(true), fd, "sla", errors)
          errors.map(&.code).should eq(["invalid_type"])

          # rejects null values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(nil), fd, "sla", errors)
          errors.map(&.code).should eq(["invalid_type"])
        end
      end

      describe "#validate_definition" do
        it "accepts equality and comparison, rejects interval, membership and currency, and accepts nil filters" do
          # accepts equality and comparison
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(
            type: DurationType.new,
            filters: [FilterCapability::Equality, FilterCapability::Comparison],
          )
          subject.validate_definition(fd, "sla", errors)
          errors.should be_empty

          # rejects interval
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(
            type: DurationType.new,
            filters: [FilterCapability::Interval],
          )
          subject.validate_definition(fd, "sla", errors)
          errors.any? { |e| e.message.includes?("interval") && e.message.includes?("duration") }.should be_true

          # rejects membership and currency
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(
            type: DurationType.new,
            filters: [FilterCapability::Membership, FilterCapability::Currency],
          )
          subject.validate_definition(fd, "sla", errors)
          errors.any?(&.message.includes?("membership")).should be_true
          errors.any?(&.message.includes?("currency")).should be_true

          # adds no errors when filters is nil
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: DurationType.new)
          subject.validate_definition(fd, "sla", errors)
          errors.should be_empty
        end
      end
    end
  end
end
