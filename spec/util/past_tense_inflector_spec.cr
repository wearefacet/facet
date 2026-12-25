# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/util/past_tense_inflector"

describe Facet::Util::PastTenseInflector do
  describe "#inflect_past" do
    it "inflects regular, irregular, compound and custom verbs" do
      inflector = Facet::Util::PastTenseInflector.new

      # with regular verbs
      {
        "work"   => "worked",
        "create" => "created",
        "update" => "updated",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with verbs ending in 'e'
      {
        "free"  => "freed",
        "agree" => "agreed",
        "die"   => "died",
        "tie"   => "tied",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with verbs ending in consonant + 'y'
      {
        "try"   => "tried",
        "apply" => "applied",
        "copy"  => "copied",
        "deny"  => "denied",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with verbs ending in vowel + 'y'
      {
        "play"   => "played",
        "stay"   => "stayed",
        "obey"   => "obeyed",
        "convey" => "conveyed",
        "enjoy"  => "enjoyed",
        "survey" => "surveyed",
        "delay"  => "delayed",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with verbs ending in 'c'
      {
        "picnic" => "picnicked",
        "panic"  => "panicked",
        "mimic"  => "mimicked",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with monosyllabic CVC verbs (final consonant doubling)
      {
        "stop" => "stopped",
        "plan" => "planned",
        "grab" => "grabbed",
        "nod"  => "nodded",
        "stir" => "stirred",
        "rub"  => "rubbed",
        "tag"  => "tagged",
        "trim" => "trimmed",
        "drop" => "dropped",
        "scan" => "scanned",
        "ship" => "shipped",
        "log"  => "logged",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with verbs ending in 'w', 'x' or 'y' (never doubled)
      {
        "snow" => "snowed",
        "fix"  => "fixed",
        "flow" => "flowed",
        "tax"  => "taxed",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with polysyllabic verbs, unstressed final syllable (no doubling)
      {
        "visit"   => "visited",
        "open"    => "opened",
        "offer"   => "offered",
        "benefit" => "benefited",
        "target"  => "targeted",
        "edit"    => "edited",
        "listen"  => "listened",
        "happen"  => "happened",
        "order"   => "ordered",
        "limit"   => "limited",
        "audit"   => "audited",
        "exit"    => "exited",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with polysyllabic verbs, stressed final syllable (doubling)
      {
        "occur"    => "occurred",
        "prefer"   => "preferred",
        "admit"    => "admitted",
        "commit"   => "committed",
        "submit"   => "submitted",
        "transfer" => "transferred",
        "regret"   => "regretted",
        "permit"   => "permitted",
        "control"  => "controlled",
        "equip"    => "equipped",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with irregular verbs
      {
        "be"    => "been",
        "get"   => "gotten",
        "write" => "written",
        "seek"  => "sought",
        "split" => "split",
        "flee"  => "fled",
        "weep"  => "wept",
        "spit"  => "spat",
        "take"  => "taken",
        "go"    => "gone",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with prefixed irregular verbs
      {
        "rebuild"  => "rebuilt",
        "rewrite"  => "rewritten",
        "undergo"  => "undergone",
        "overtake" => "overtaken",
        "mislead"  => "misled",
        "foresee"  => "foreseen",
        "undo"     => "undone",
        "withhold" => "withheld",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with compound verb_object inputs (event naming)
      {
        "create_object" => "object_created",
        "delete_user"   => "user_deleted",
        "submit_form"   => "form_submitted",
      }.each do |input, expected|
        inflector.inflect_past(input).should eq(expected)
      end

      # with non-letter characters: normalizes separators to underscores
      inflector.inflect_past("create-object").should eq("object_created")

      # with custom verb exceptions: uses the custom exception table and falls
      # back to rules for verbs not in the custom table
      custom = Facet::Util::PastTenseInflector.new(
        verb_exceptions: {"ping" => "pinged!"}
      )
      custom.inflect_past("ping").should eq("pinged!")
      custom.inflect_past("stop").should eq("stopped")
    end
  end

  describe "#pluralize" do
    it "handles exceptions and regular words and leaves count <= 1 unchanged" do
      # handles exceptions
      inflector = Facet::Util::PastTenseInflector.new
      inflector.pluralize("child").should eq("children")
      inflector.pluralize("person").should eq("people")

      # handles regular words
      inflector = Facet::Util::PastTenseInflector.new
      inflector.pluralize("user").should eq("users")
      inflector.pluralize("city").should eq("cities")
      inflector.pluralize("stay").should eq("stays")

      # returns the word unchanged when count <= 1
      inflector = Facet::Util::PastTenseInflector.new
      inflector.pluralize("user", 1).should eq("user")
    end
  end

  describe "#singularize" do
    it "handles exceptions and regular words" do
      # handles exceptions
      inflector = Facet::Util::PastTenseInflector.new
      inflector.singularize("children").should eq("child")
      inflector.singularize("people").should eq("person")

      # handles regular words
      inflector = Facet::Util::PastTenseInflector.new
      inflector.singularize("users").should eq("user")
      inflector.singularize("cities").should eq("city")
    end
  end
end
