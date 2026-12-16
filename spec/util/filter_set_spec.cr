# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/util/filter_set"

# Unit spec for the slimmed `Util::FilterSet`. Clause emission moved to
# `Util::PredicateCompiler` — see `spec/util/predicate_compiler_spec.cr`.
# What stays here is the filter-key grammar and the `__in` entry bound.

alias FS = Facet::Util::FilterSet

describe Facet::Util::FilterSet do
  describe ".parse_filter_key" do
    it "splits on double underscore" do
      FS.parse_filter_key("salary__gt").should eq({"salary", "gt"})
    end

    it "defaults op to eq when no separator" do
      FS.parse_filter_key("name").should eq({"name", "eq"})
    end

    it "splits on first double underscore only" do
      FS.parse_filter_key("a__b__c").should eq({"a", "b__c"})
    end
  end

  describe "MAX_IN_VALUES" do
    it "keeps the __in entry bound at 100" do
      FS::MAX_IN_VALUES.should eq(100)
    end
  end
end
