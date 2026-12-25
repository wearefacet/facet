# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/document/collection_version"

describe "Document::CollectionVersion sidecar identifier guard", tags: "db" do
  it "rejects a non-identifier sidecar column before any SQL is built" do
    with_db do |db|
      expect_raises(ArgumentError, /not a valid SQL-safe identifier/) do
        Facet::Document::CollectionVersion.sidecar_collection_version(
          db, "production", "WorkOrder", "target' OR '1'='1", "production.WorkOrder.w1"
        )
      end

      # A valid column still reaches the query (nil for an empty doctype).
      Facet::Document::CollectionVersion.sidecar_collection_version(
        db, "production", "WorkOrder", "target", "production.WorkOrder.w1"
      ).should be_nil
    end
  end
end
