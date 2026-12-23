# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"

module Facet
  module Doctype
    describe FileType do
      subject = FileType.new

      it "has type_name 'file'" do
        subject.type_name.should eq("file")
      end

      # ── validate (ULID shape) ───────────────────────────────────────────

      describe "#validate" do
        it "checks artifact id shape by case" do
          # passes for a 26-character ULID
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("01HZZZZZZZZZZZZZZZZZZZZZZZ"), FieldDefinition.new(type: FileType.new), "avatar", errors)
          errors.should be_empty

          # rejects non-string values
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new(42), FieldDefinition.new(type: FileType.new), "avatar", errors)
          errors.map(&.code).should eq(["invalid_type"])

          # rejects a malformed ULID
          errors = [] of Facet::ValidationError
          subject.validate(JSON::Any.new("not-a-ulid"), FieldDefinition.new(type: FileType.new), "avatar", errors)
          errors.map(&.code).should eq(["invalid_format"])
        end
      end

      # ── validate_definition (accept allow-list) ────────────────────────

      describe "#validate_definition" do
        it "checks accept patterns by case" do
          # adds no errors when accept is absent
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: FileType.new)
          subject.validate_definition(fd, "avatar", errors)
          errors.should be_empty

          # adds no errors for valid accept patterns
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: FileType.new, accept: ["image/*", "application/pdf"])
          subject.validate_definition(fd, "avatar", errors)
          errors.should be_empty

          # adds an error for a malformed accept pattern
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: FileType.new, accept: ["image/*", "not-a-mime"])
          subject.validate_definition(fd, "avatar", errors)
          errors.size.should eq(1)
          errors.first.field.should eq("avatar.accept")
          errors.first.code.should eq("invalid_format")
          errors.first.message.should eq("invalid MIME pattern 'not-a-mime' (expected 'type/subtype', subtype may be '*')")

          # rejects a wildcard type
          errors = [] of Facet::ValidationError
          fd = FieldDefinition.new(type: FileType.new, accept: ["*/vnd.ms-excel"])
          subject.validate_definition(fd, "avatar", errors)
          errors.size.should eq(1)
          errors.first.field.should eq("avatar.accept")
          errors.first.code.should eq("invalid_format")
          errors.first.message.should eq("invalid MIME pattern '*/vnd.ms-excel' (expected 'type/subtype', subtype may be '*')")
        end
      end
    end
  end
end
