# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"

module Facet::RBAC
  describe ScopeValue do
    # ── parse ──────────────────────────────────────────────────────────────

    describe ".parse" do
      it "parses reserved, literal, null and organizational-unit values" do
        # parses reserved scope values
        # parses $self as Self type
        sv = ScopeValue.parse("$self")
        sv.type.should eq(ScopeValueType::Self)
        sv.raw.should eq("$self")
        # parses $set_name as ContextSet type
        sv = ScopeValue.parse("$my_teams")
        sv.type.should eq(ScopeValueType::ContextSet)
        sv.raw.should eq("$my_teams")
        # parses $null as Null type
        sv = ScopeValue.parse("$null")
        sv.type.should eq(ScopeValueType::Null)
        sv.raw.should eq("$null")
        # parses $organizational_unit as OrganizationalUnit type
        sv = ScopeValue.parse("$organizational_unit")
        sv.type.should eq(ScopeValueType::OrganizationalUnit)
        sv.raw.should eq("$organizational_unit")

        # parses literal string values
        # parses a literal string as Literal type
        sv = ScopeValue.parse("engineering")
        sv.type.should eq(ScopeValueType::Literal)
        sv.raw.should eq("engineering")
        # parses a numeric string as Literal type
        sv = ScopeValue.parse("42")
        sv.type.should eq(ScopeValueType::Literal)
        sv.raw.should eq("42")
        # parses a boolean literal string as Literal type
        sv = ScopeValue.parse("true")
        sv.type.should eq(ScopeValueType::Literal)
        sv.raw.should eq("true")

        # does not parse $null as a context set
        ScopeValue.parse("$null").context_set?.should be_false
        ScopeValue.parse("$null").context_set_name.should be_nil

        # does not parse $organizational_unit as a context set
        ScopeValue.parse("$organizational_unit").context_set?.should be_false
        ScopeValue.parse("$organizational_unit").context_set_name.should be_nil
      end
    end

    # ── context_set? ───────────────────────────────────────────────────────

    describe "#context_set?" do
      it "identifies only context set values" do
        # returns true for a context set value
        ScopeValue.parse("$my_teams").context_set?.should be_true
        # returns false for $self
        ScopeValue.parse("$self").context_set?.should be_false
        # returns false for a literal
        ScopeValue.parse("engineering").context_set?.should be_false
      end
    end

    # ── context_set_name ───────────────────────────────────────────────────

    describe "#context_set_name" do
      it "returns the name without $ prefix, or nil for $self and literals" do
        # returns the name without $ prefix
        ScopeValue.parse("$my_teams").context_set_name.should eq("my_teams")

        # returns nil for $self
        ScopeValue.parse("$self").context_set_name.should be_nil

        # returns nil for a literal
        ScopeValue.parse("engineering").context_set_name.should be_nil
      end
    end

    # ── equality ───────────────────────────────────────────────────────────

    describe "#==" do
      it "compares by type and raw" do
        # is equal when type and raw match
        ScopeValue.parse("$self").should eq(ScopeValue.parse("$self"))

        # is not equal when type differs
        ScopeValue.parse("$self").should_not eq(ScopeValue.parse("$team"))

        # is not equal when raw differs
        ScopeValue.parse("$team_a").should_not eq(ScopeValue.parse("$team_b"))
      end
    end
  end
end
