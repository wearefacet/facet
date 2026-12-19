# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "../../src/util/pagination"

# Unit spec for `Util::Pagination` — the overflow-safe offset arithmetic
# shared by every list service. Pure logic: no database, no HTTP.

describe Facet::Util::Pagination do
  it "computes the offset for a normal page" do
    Facet::Util::Pagination.offset(1, 100).should eq(0)
    Facet::Util::Pagination.offset(2, 100).should eq(100)
    Facet::Util::Pagination.offset(3, 25).should eq(50)
  end

  it "accepts the maximum Int32 offset boundary" do
    Facet::Util::Pagination.offset(Int32::MAX, 1).should eq(Int32::MAX - 1)
  end

  it "rejects a non-positive page or page size" do
    Facet::Util::Pagination.offset(0, 10).should be_nil
    Facet::Util::Pagination.offset(-1, 10).should be_nil
    Facet::Util::Pagination.offset(1, 0).should be_nil
    Facet::Util::Pagination.offset(1, -5).should be_nil
  end

  it "rejects an offset above Int32::MAX instead of overflowing" do
    Facet::Util::Pagination.offset(Int32::MAX, 1000).should be_nil
    Facet::Util::Pagination.offset(46_342, 46_342).should be_nil
    Facet::Util::Pagination.offset(Int32::MAX, 2).should be_nil
  end

  it "returns the shared 422 service error" do
    error = Facet::Util::Pagination.error
    error.status.should eq(422)
    error.message.should eq(Facet::Util::Pagination::ERROR_MESSAGE)
  end
end
