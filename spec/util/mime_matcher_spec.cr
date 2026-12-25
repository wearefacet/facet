# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/util/mime_matcher"

# Pure-logic coverage of MIME pattern validation and matching used by
# the `file` field's `accept` constraint. The DB-backed gate is exercised
# in `spec/document/file_mime_check_spec.cr`.
describe Facet::Util::MimeMatcher do
  describe ".valid_pattern?" do
    it "checks pattern cases" do
      # accepts a concrete type/subtype
      Facet::Util::MimeMatcher.valid_pattern?("application/pdf").should be_true
      Facet::Util::MimeMatcher.valid_pattern?("image/png").should be_true

      # accepts a wildcard subtype
      Facet::Util::MimeMatcher.valid_pattern?("image/*").should be_true
      Facet::Util::MimeMatcher.valid_pattern?("application/*").should be_true

      # rejects a wildcard type
      # `*/vnd.something` is intentionally not supported — omit `accept`
      # to allow any MIME. The implicit semantic is the same and avoids a
      # confusing synonym.
      Facet::Util::MimeMatcher.valid_pattern?("*/vnd.ms-excel").should be_false

      # rejects malformed patterns
      Facet::Util::MimeMatcher.valid_pattern?("image").should be_false
      Facet::Util::MimeMatcher.valid_pattern?("image/").should be_false
      Facet::Util::MimeMatcher.valid_pattern?("/png").should be_false
      Facet::Util::MimeMatcher.valid_pattern?("*").should be_false
      Facet::Util::MimeMatcher.valid_pattern?("").should be_false
    end
  end

  describe ".matches?" do
    it "checks matching cases" do
      # matches a concrete pattern exactly
      Facet::Util::MimeMatcher.matches?("application/pdf", ["application/pdf"]).should be_true
      Facet::Util::MimeMatcher.matches?("image/png", ["application/pdf"]).should be_false

      # matches a wildcard subtype
      Facet::Util::MimeMatcher.matches?("image/png", ["image/*"]).should be_true
      Facet::Util::MimeMatcher.matches?("image/jpeg", ["image/*"]).should be_true
      Facet::Util::MimeMatcher.matches?("application/pdf", ["image/*"]).should be_false

      # matches any of several patterns
      patterns = ["image/*", "application/pdf"]
      Facet::Util::MimeMatcher.matches?("image/png", patterns).should be_true
      Facet::Util::MimeMatcher.matches?("application/pdf", patterns).should be_true
      Facet::Util::MimeMatcher.matches?("application/json", patterns).should be_false

      # does not match across the type boundary
      # Wildcard on subtype never widens to a different type — `image/*`
      # must not match `imagepng` or a stripped `png`.
      Facet::Util::MimeMatcher.matches?("imagepng", ["image/*"]).should be_false
      Facet::Util::MimeMatcher.matches?("png", ["image/*"]).should be_false
    end
  end
end
