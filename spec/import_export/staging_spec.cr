# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/import_export/staging"

# `Staging.read_capped_body` reads the live request body. Once the cap is
# crossed it must drain the rest up to a hard ceiling before answering 413 —
# otherwise the edge (Caddy) sees a half-read upstream exchange and reports
# 502 instead of relaying the 413. These specs pin the drain: the reader
# consumes the whole body (up to the hard ceiling) before it returns.

# An IO that yields `size` filler bytes without allocating them, and counts
# how many were read. `pos` is the number of bytes the reader consumed.
private class FillerIO < IO
  getter pos : Int64 = 0

  def initialize(@size : Int64, @byte : UInt8 = 0x61_u8)
  end

  def read(slice : Bytes) : Int32
    remaining = @size - @pos
    return 0 if remaining <= 0
    n = Math.min(remaining, slice.size.to_i64).to_i
    slice[0, n].fill(@byte)
    @pos += n
    n
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("FillerIO is not writable")
  end
end

private def capped_body_env(io : IO) : HTTP::Server::Context
  request = HTTP::Request.new("POST", "/Api/x/Y/import", body: io)
  HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
end

describe Facet::ImportExport::Staging do
  before_each do
    Facet::Config.reset!
    Facet::Config.instance
  end

  describe ".read_capped_body" do
    it "returns the body when it is within the cap" do
      cap = Facet::Config.instance.artifact.max_upload_bytes
      io = FillerIO.new(cap)
      context = capped_body_env(io)

      result = Facet::ImportExport::Staging.read_capped_body(context)
      result.should be_a(String)
      result.as(String).bytesize.should eq(cap)
      io.pos.should eq(cap)
    end

    it "drains the body before answering 413 when the cap is crossed" do
      cap = Facet::Config.instance.artifact.max_upload_bytes
      # One byte past the cap: the reader drains the remainder, so the whole
      # body is consumed before the 413 is returned.
      io = FillerIO.new(cap + 1)
      context = capped_body_env(io)

      result = Facet::ImportExport::Staging.read_capped_body(context)
      result.should be_a(Facet::ImportExport::Staging::BodyError)
      result.as(Facet::ImportExport::Staging::BodyError).status.should eq(413)
      io.pos.should eq(cap + 1)
    end

    it "stops draining past the hard ceiling and answers 413" do
      cap = Facet::Config.instance.artifact.max_upload_bytes
      # Well past 2x the cap: the reader stops draining (the connection
      # closes), so the body is not fully consumed.
      size = cap * 2 + 1_000_000
      io = FillerIO.new(size)
      context = capped_body_env(io)

      result = Facet::ImportExport::Staging.read_capped_body(context)
      result.should be_a(Facet::ImportExport::Staging::BodyError)
      result.as(Facet::ImportExport::Staging::BodyError).status.should eq(413)
      io.pos.should be < size
    end
  end
end
