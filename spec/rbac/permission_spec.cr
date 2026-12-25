# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"

module Facet::RBAC
  describe Permission do
    # ── from_json ──────────────────────────────────────────────────────────

    describe ".from_json" do
      it "parses permission fields and scope forms" do
        # parses a minimal permission with no scope (unrestricted)
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project"})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # parses a permission with the $all scope (string form, unrestricted)
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": "$all"})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # parses a permission with a single named scope alias (legacy string form)
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": "$mine"})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq(["$mine"])
        perm.unrestricted?.should be_false
        perm.scope_aliases.should eq(["mine"])
        # parses a permission with a single-element scope array (canonical form)
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$mine"]})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq(["$mine"])
        perm.unrestricted?.should be_false
        perm.scope_aliases.should eq(["mine"])
        # parses a permission with multiple scope aliases (OR semantics)
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$mine", "$global"]})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq(["$mine", "$global"])
        perm.unrestricted?.should be_false
        perm.scope_aliases.should eq(["mine", "global"])
        # collapses to unrestricted when $all appears in an array scope
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$all", "$mine"]})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # keeps an unaliased scope (without $ prefix) verbatim in scope_aliases
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["mine"]})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project"])
        perm.scope.should eq(["mine"])
        perm.unrestricted?.should be_false
        perm.scope_aliases.should eq(["mine"])
        # parses a nested path (domain.Root.Child)
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project.Comment"})))
        perm.action.should eq("read")
        perm.domain.should eq("crm")
        perm.path.should eq(["Project", "Comment"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # parses a hyphenated domain
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "qa-final.WorkItem"})))
        perm.action.should eq("read")
        perm.domain.should eq("qa-final")
        perm.path.should eq(["WorkItem"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # parses a wildcard permission
        perm = Permission.from_json(JSON.parse(%({"action": "*", "on": "*.*"})))
        perm.action.should eq("*")
        perm.domain.should eq("*")
        perm.path.should eq(["*"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
      end

      it "rejects malformed permission fields" do
        # raises ArgumentError when 'action' is missing
        expect_raises(ArgumentError, /action/) do
          Permission.from_json(JSON.parse(%({"on": "crm.Project"})))
        end
        # raises ArgumentError when 'on' is missing
        expect_raises(ArgumentError, /on/) do
          Permission.from_json(JSON.parse(%({"action": "read"})))
        end
        # raises ArgumentError when scope is a non-string scalar
        expect_raises(ArgumentError, /string or an array of strings/) do
          Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": 5})))
        end
        # raises ArgumentError when scope array contains a non-string
        expect_raises(ArgumentError, /entries must be strings/) do
          Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$mine", 5]})))
        end
      end
    end

    # ── matches_action? ────────────────────────────────────────────────────

    describe "#matches_action?" do
      it "checks exact and wildcard actions" do
        # matches exact action
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.matches_action?("read").should be_true
        # matches wildcard action
        perm = Permission.new(action: "*", domain: "crm", path: ["Project"])
        perm.matches_action?("update").should be_true
        # does not match a different action
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.matches_action?("delete").should be_false
      end
    end

    # ── matches_path? ──────────────────────────────────────────────────────

    describe "#matches_path?" do
      it "checks domain and path reach" do
        # matches exact domain and path
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.matches_path?("crm", ["Project"]).should be_true
        # matches prefix path (parent matches child)
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.matches_path?("crm", ["Project", "Comment"]).should be_true
        # does not match different domain
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.matches_path?("hr", ["Project"]).should be_false
        # does not match different path
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.matches_path?("crm", ["Task"]).should be_false
        # wildcard domain matches everything
        perm = Permission.new(action: "read", domain: "*", path: ["*"])
        perm.matches_path?("any", ["Thing"]).should be_true
        # does not match when target path is shorter than permission path
        perm = Permission.new(action: "read", domain: "crm", path: ["Project", "Comment"])
        perm.matches_path?("crm", ["Project"]).should be_false
      end
    end

    # ── covers_create? ─────────────────────────────────────────────────────

    describe "#covers_create?" do
      it "checks action and path" do
        # returns true when action is create and path matches
        perm = Permission.new(action: "create", domain: "crm", path: ["Project"])
        perm.covers_create?("crm", ["Project"]).should be_true
        # returns false when action is not create
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.covers_create?("crm", ["Project"]).should be_false
        # returns false when path does not match
        perm = Permission.new(action: "create", domain: "crm", path: ["Project"])
        perm.covers_create?("hr", ["Project"]).should be_false
      end
    end

    # ── wildcard? ──────────────────────────────────────────────────────────

    describe "#wildcard?" do
      it "identifies full wildcard permissions" do
        # returns true for *.* with * action
        perm = Permission.new(action: "*", domain: "*", path: ["*"])
        perm.wildcard?.should be_true
        # returns false for non-wildcard domain
        perm = Permission.new(action: "*", domain: "crm", path: ["*"])
        perm.wildcard?.should be_false
        # returns false for non-wildcard action
        perm = Permission.new(action: "read", domain: "*", path: ["*"])
        perm.wildcard?.should be_false
      end
    end

    # ── unrestricted? / scope_aliases ─────────────────────────────────────

    describe "#unrestricted? / #scope_aliases" do
      it "checks scope normalization" do
        # treats absent scope as unrestricted
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # treats $all as unrestricted
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"], scope: ["$all"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
        # strips $ from each named scope alias
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"], scope: ["$mine", "$global"])
        perm.scope.should eq(["$mine", "$global"])
        perm.unrestricted?.should be_false
        perm.scope_aliases.should eq(["mine", "global"])
        # defaults scope to an empty array when omitted in initializer
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        perm.scope.should eq([] of String)
        perm.unrestricted?.should be_true
        perm.scope_aliases.should eq([] of String)
      end
    end

    # ── to_h ───────────────────────────────────────────────────────────────

    describe "#to_h" do
      it "checks canonical scope serialization" do
        # round-trips a single-scope permission as an array
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": "$mine"})))
        perm.to_h.should eq(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$mine"]})).as_h)
        # round-trips a multi-scope permission as an array, preserving order
        perm = Permission.from_json(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$mine", "$global"]})))
        perm.to_h.should eq(JSON.parse(%({"action": "read", "on": "crm.Project", "scope": ["$mine", "$global"]})).as_h)
      end

      it "omits scope key for unrestricted permissions" do
        perm = Permission.new(action: "read", domain: "crm", path: ["Project"])
        h = perm.to_h
        h["action"]?.should_not be_nil
        h["scope"]?.should be_nil
      end
    end
  end
end
