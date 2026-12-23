# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/util/string_util"

describe Facet::Util::StringUtil do
  describe ".truncate" do
    it "truncates by length, ellipsis, minimum max and codepoints" do
      # returns the input unchanged when its length is at most max
      described = Facet::Util::StringUtil

      described.truncate("short", 10).should eq("short")
      described.truncate("exact", 5).should eq("exact")
      described.truncate("", 5).should eq("")

      # appends the ellipsis and total length equals max when input is longer
      described = Facet::Util::StringUtil

      result = described.truncate("a" * 100, 10)
      result.size.should eq(10)
      result.should eq("aaaaaaa...")

      result = described.truncate("Hello, world!", 8)
      result.size.should eq(8)
      result.should eq("Hello...")

      # supports a custom ellipsis
      described = Facet::Util::StringUtil

      result = described.truncate("a" * 100, 10, ellipsis: "…")
      result.size.should eq(10)
      result.should eq(("a" * 9) + "…")

      # clamps to ellipsis truncated to max when max is smaller than the ellipsis
      described = Facet::Util::StringUtil

      described.truncate("abcdef", 2).should eq("..")
      described.truncate("abcdef", 1).should eq(".")
      described.truncate("abcdef", 0).should eq("")

      # is codepoint-aware, not byte-aware
      described = Facet::Util::StringUtil

      # "é" is two bytes in UTF-8 but one codepoint.
      input = "é" * 10
      result = described.truncate(input, 5)
      result.size.should eq(5)
      result.should eq("éé...")
    end
  end

  describe ".humanize" do
    it "capitalizes underscore, hyphen, single-word and empty strings" do
      # capitalizes words separated by underscores
      Facet::Util::StringUtil.humanize("in_progress").should eq("In Progress")

      # capitalizes words separated by hyphens
      Facet::Util::StringUtil.humanize("on-hold").should eq("On Hold")

      # handles a single word
      Facet::Util::StringUtil.humanize("done").should eq("Done")

      # handles empty string
      Facet::Util::StringUtil.humanize("").should eq("")
    end
  end
end
