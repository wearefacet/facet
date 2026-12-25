# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"

# `IAM::LoginTiming` — the unknown-email timing equalizer. The average starts
# at the default and folds in each recorded bcrypt verify duration.
describe Facet::IAM::LoginTiming do
  it "starts at the default and folds recorded verify durations into the average" do
    Facet::IAM::LoginTiming.reset!
    Facet::IAM::LoginTiming.average.should eq(200.milliseconds)

    # The first sample replaces the default.
    Facet::IAM::LoginTiming.record_verify(100.milliseconds)
    Facet::IAM::LoginTiming.average.should eq(100.milliseconds)

    # The second averages with the first.
    Facet::IAM::LoginTiming.record_verify(200.milliseconds)
    Facet::IAM::LoginTiming.average.should eq(150.milliseconds)

    # A non-positive sample is ignored.
    Facet::IAM::LoginTiming.record_verify(Time::Span.zero)
    Facet::IAM::LoginTiming.average.should eq(150.milliseconds)
  end
end
