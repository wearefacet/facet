# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"

# `Facet::LSN` — the WAL position token of the read-replica routing.
describe Facet::LSN do
  it "parses the X/Y hex form" do
    Facet::LSN.parse?("0/0").not_nil!.value.should eq(0_u64)
    Facet::LSN.parse?("0/3A1F2C8").not_nil!.value.should eq(0x3A1F2C8_u64)
    Facet::LSN.parse?("16/B374D848").not_nil!.value.should eq((0x16_u64 << 32) | 0xB374D848_u64)
  end

  it "orders across the high 32 bits numerically" do
    # "9/0" < "10/0" numerically, though "9/0" > "10/0" as strings.
    nine = Facet::LSN.parse?("9/0").not_nil!
    ten = Facet::LSN.parse?("10/0").not_nil!
    (nine < ten).should be_true
  end

  it "rejects malformed input without raising" do
    Facet::LSN.parse?("").should be_nil
    Facet::LSN.parse?("123").should be_nil
    Facet::LSN.parse?("/").should be_nil
    Facet::LSN.parse?("ZZ/0").should be_nil
    Facet::LSN.parse?(nil).should be_nil
    # A half exceeding 32 bits would not round-trip through `to_s`.
    Facet::LSN.parse?("100000000/0").should be_nil
  end

  it "round-trips through to_s" do
    Facet::LSN.parse?("16/B374D848").not_nil!.to_s.should eq("16/B374D848")
    Facet::LSN.zero.to_s.should eq("0/0")
  end
end
