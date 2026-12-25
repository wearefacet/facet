# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/body_limit"

# A source that never reaches EOF and counts how many bytes were consumed.
private class EndlessFillIO < IO
  getter served : Int64 = 0_i64

  def read(slice : Bytes) : Int32
    return 0 if slice.empty?
    slice.fill(0x61_u8)
    @served += slice.size
    slice.size
  end

  def write(slice : Bytes) : NoReturn
    raise IO::Error.new("read-only")
  end
end

describe Facet::HTTP::BodyLimit do
  describe ".read_capped" do
    it "stops an endless stream at the cap and reports truncation" do
      source = EndlessFillIO.new
      result = Facet::HTTP::BodyLimit.read_capped(source, 4096_i64)

      result[:truncated].should be_true
      result[:body].bytesize.should eq(4096)
      result[:body].should eq("a" * 4096)
      # At most one extra byte is read to detect the overflow.
      source.served.should be <= 4097_i64
    end

    it "leaves a body at the cap untouched" do
      result = Facet::HTTP::BodyLimit.read_capped(IO::Memory.new("a" * 100), 100_i64)

      result[:truncated].should be_false
      result[:body].should eq("a" * 100)
    end

    it "reports truncation when the body is one byte over the cap" do
      result = Facet::HTTP::BodyLimit.read_capped(IO::Memory.new("a" * 101), 100_i64)

      result[:truncated].should be_true
      result[:body].should eq("a" * 100)
    end

    it "handles an empty body" do
      result = Facet::HTTP::BodyLimit.read_capped(IO::Memory.new(""), 100_i64)

      result[:truncated].should be_false
      result[:body].should eq("")
    end
  end

  describe ".read_response" do
    it "bounds an endless response body and raises LimitExceeded" do
      source = EndlessFillIO.new
      ex = expect_raises(Facet::HTTP::BodyLimit::LimitExceeded) do
        Facet::HTTP::BodyLimit.read_response(source, 4096_i64, "OIDC response body")
      end

      ex.limit.should eq(4096_i64)
      ex.message.not_nil!.should contain("OIDC response body exceeds")
      source.served.should be <= 4097_i64
    end

    it "returns a body within the cap" do
      body = Facet::HTTP::BodyLimit.read_response(IO::Memory.new("pong"), 4096_i64)
      body.should eq("pong")
    end
  end
end
