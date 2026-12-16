# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"

module Facet::RBAC
  describe TemplateMerge do
    # The shared fixture set is the contract between the backend merge and
    # the frontend port (`rbacModel.ts` → `mergeTemplates()`). Each fixture
    # carries the template contents in `template_refs` order and the
    # expected merged `permissions` / `visible_tags`.
    fixtures_dir = File.join(__DIR__, "..", "fixtures", "rbac", "template_merge")

    Dir.glob(File.join(fixtures_dir, "*.json")).sort.each do |path|
      fixture = JSON.parse(File.read(path))
      name = fixture["name"].as_s

      it "merges fixture '#{name}'" do
        templates = fixture["templates"].as_a
        expected = fixture["expected"]

        merged = TemplateMerge.merge(templates)

        merged.permissions_json.should eq(expected["permissions"].as_a)
        merged.visible_tags_json.should eq(expected["visible_tags"].as_h)
      end
    end

    it "preserves template_refs order across distinct lines" do
      templates = [
        JSON.parse(%({"permissions": [{"action": "read", "on": "crm.Deal"}]})),
        JSON.parse(%({"permissions": [{"action": "update", "on": "crm.Deal"}]})),
      ]
      merged = TemplateMerge.merge(templates)
      merged.permissions.map(&.action).should eq(["read", "update"])
    end
  end
end
