# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/assistant/title"

# `Facet::Assistant::Title.from_content` — the mechanical auto-title derivation
# for a conversation's first user message. The chat window prepends a
# `[Page context: …]` line to every message; that scaffolding must never
# become a user-visible title (UIX-06).
module Facet
  describe Assistant::Title do
    it "collapses whitespace, trims, and caps at 60 characters" do
      Assistant::Title.from_content("  hello\n\n  world  ").should eq("hello world")
      long = "a" * 100
      Assistant::Title.from_content(long).should eq("a" * 59 + "…")
    end

    it "returns nil for blank content" do
      Assistant::Title.from_content(nil).should be_nil
      Assistant::Title.from_content("   ").should be_nil
    end

    it "strips a leading [Page context: …] prefix before titling" do
      content = "[Page context: Viewing: Northwind (draft) · check]\n\ncreate a Department doctype with name and color"
      Assistant::Title.from_content(content).should eq("create a Department doctype with name and color")
    end

    it "strips the prefix even when it is the whole message" do
      Assistant::Title.from_content("[Page context: Viewing: _draft · overview]").should be_nil
    end

    it "keeps a bracket block that is not the page-context prefix" do
      Assistant::Title.from_content("[URGENT] fix the schema").should eq("[URGENT] fix the schema")
    end
  end
end
