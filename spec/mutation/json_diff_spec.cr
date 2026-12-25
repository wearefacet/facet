# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "../../src/mutation/json_diff"

describe Facet::Mutation::JsonDiff do
  describe ".diff" do
    it "diffs scalar, nested, array, null, removal and serialization cases" do
      # returns empty diffs for identical and empty JSON objects
      # returns an empty diff for identical JSON objects
      old = JSON.parse(%({"a": 1, "b": "hello"}))
      new = JSON.parse(%({"a": 1, "b": "hello"}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.should be_empty

      # returns an empty diff for identical nested objects
      old = JSON.parse(%({"a": {"b": 1, "c": 2}}))
      new = JSON.parse(%({"a": {"b": 1, "c": 2}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.should be_empty

      # returns empty result for empty objects
      old = JSON.parse(%({}))
      new = JSON.parse(%({}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.should be_empty

      # detects scalar value changes
      # detects a scalar value change
      old = JSON.parse(%({"submitted": false}))
      new = JSON.parse(%({"submitted": true}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["submitted"]
      entry.value.should be_true
      result.unset.should be_empty

      # handles boolean values
      old = JSON.parse(%({"flag": false}))
      new = JSON.parse(%({"flag": true}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["flag"]
      entry.value.should be_true

      # handles number values
      old = JSON.parse(%({"count": 1}))
      new = JSON.parse(%({"count": 42}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["count"]
      entry.value.should eq 42

      # detects top-level and nested key additions
      # detects a new top-level key
      old = JSON.parse(%({}))
      new = JSON.parse(%({"submitted_by": "01JUSER..."}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["submitted_by"]
      entry.value.should eq "01JUSER..."
      result.unset.should be_empty

      # detects a nested key addition
      old = JSON.parse(%({"address": {"city": "Paris"}}))
      new = JSON.parse(%({"address": {"city": "Paris", "country": "France"}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["address", "country"]
      entry.value.should eq "France"
      result.unset.should be_empty

      # detects top-level, nested, and deep key removals
      # detects a removed top-level key
      old = JSON.parse(%({"draft_token": "abc123"}))
      new = JSON.parse(%({}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.unset.size.should eq 1
      result.unset.first.should eq ["draft_token"]
      result.set.should be_empty

      # detects a nested key removal
      old = JSON.parse(%({"address": {"city": "Paris", "zip": "75001"}}))
      new = JSON.parse(%({"address": {"city": "Paris"}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.unset.size.should eq 1
      result.unset.first.should eq ["address", "zip"]
      result.set.should be_empty

      # detects deep nested removal
      old = JSON.parse(%({"level1": {"level2": {"a": 1, "b": 2}}}))
      new = JSON.parse(%({"level1": {"level2": {"a": 1}}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.unset.should contain ["level1", "level2", "b"]

      # detects nested value changes at any depth
      # detects a nested value change
      old = JSON.parse(%({"address": {"city": "Paris", "zip": "75001"}}))
      new = JSON.parse(%({"address": {"city": "Bangkok", "zip": "75001"}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["address", "city"]
      entry.value.should eq "Bangkok"
      result.unset.should be_empty

      # detects deep nested changes
      old = JSON.parse(%({"level1": {"level2": {"level3": "old"}}}))
      new = JSON.parse(%({"level1": {"level2": {"level3": "new"}}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["level1", "level2", "level3"]
      entry.value.should eq "new"

      # does not recurse into arrays (treats them as atomic values)
      old = JSON.parse(%({"tags": ["a", "b"]}))
      new = JSON.parse(%({"tags": ["a", "b", "c"]}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["tags"]
      entry.value.should eq JSON.parse(%(["a", "b", "c"]))
      result.unset.should be_empty

      # handles mixed: set + unset in one diff
      old = JSON.parse(%({"submitted": false, "draft_token": "abc123"}))
      new = JSON.parse(%({"submitted": true, "submitted_by": "01JUSER..."}))

      result = Facet::Mutation::JsonDiff.diff(old, new)

      # Find set entries by path
      set_paths = result.set.map(&.path)
      set_paths.should contain ["submitted"]
      set_paths.should contain ["submitted_by"]

      # Find unset entries by path
      result.unset.should contain ["draft_token"]

      # matches the example from the specification
      old = JSON.parse(%({"submitted": false, "submitted_by": null, "address": {"city": "Paris"}, "draft_token": "abc"}))
      new = JSON.parse(%({"submitted": true, "submitted_by": "01JUSER...", "address": {"city": "Bangkok"}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)

      result.set.find { |e| e.path == ["submitted"] }.try(&.value).should be_true
      result.set.find { |e| e.path == ["submitted_by"] }.try(&.value).should eq "01JUSER..."
      result.set.find { |e| e.path == ["address", "city"] }.try(&.value).should eq "Bangkok"
      result.unset.should contain ["draft_token"]

      # handles null values properly
      old = JSON.parse(%({"a": null}))
      new = JSON.parse(%({"a": "value"}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["a"]
      entry.value.should eq "value"
      result.unset.should be_empty

      # serializes to JSON correctly
      old = JSON.parse(%({"name": "Alice", "age": 30}))
      new = JSON.parse(%({"name": "Alice", "age": 31, "city": "Paris"}))

      result = Facet::Mutation::JsonDiff.diff(old, new)

      json_str = result.to_json
      parsed = JSON.parse(json_str)

      parsed["set"].should be_a(JSON::Any)
      parsed["unset"].should be_a(JSON::Any)

      set_array = parsed["set"].as_a
      set_array.any? { |e| e["path"] == ["age"] && e["value"] == 31 }.should be_true
      set_array.any? { |e| e["path"] == ["city"] && e["value"] == "Paris" }.should be_true
      parsed["unset"].as_a.should be_empty

      # detects type changes (string -> object)
      old = JSON.parse(%({"a": "string"}))
      new = JSON.parse(%({"a": {"b": 1}}))

      result = Facet::Mutation::JsonDiff.diff(old, new)
      result.set.size.should eq 1

      entry = result.set.first
      entry.path.should eq ["a"]
      entry.value.should eq JSON.parse(%({"b": 1}))
    end
  end
end
