# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "../../../src/domain/portable/export"

# The compile-time embed of the project version. `facet version` prints this
# constant and every portable bundle stamps it as `facet_version` — if the
# macro loses `shard.yml`, both silently degrade to `"unknown"`.
describe "FACET_VERSION" do
  it "carries the shard.yml version, not the fallback" do
    FACET_VERSION.should_not eq("unknown")
    FACET_VERSION.should match(/\A\d+\.\d+\.\d+/)
  end
end
