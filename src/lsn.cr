# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  # A PostgreSQL WAL position (Log Sequence Number), the read-after-write
  # consistency token of the read-replica routing.
  #
  # PostgreSQL prints an LSN as two hexadecimal numbers joined by a slash —
  # `X/Y`, where `X` is the high 32 bits and `Y` the low 32 bits. The whole
  # position compares as `(X << 32) | Y`. Values travel as strings on the
  # wire (`X-Facet-LSN` header, event `lsn` field, `X-Facet-Min-LSN`
  # request header); this type is the in-process numeric form.
  #
  # `parse?` never raises: client-supplied values may be garbage, and an
  # invalid token must be ignored, not fail the request.
  struct LSN
    include Comparable(LSN)

    # The zero position — no commit yet.
    ZERO = new(0_u64)

    getter value : UInt64

    def initialize(@value : UInt64)
    end

    # Returns the zero position.
    def self.zero : LSN
      ZERO
    end

    # Parses `X/Y` hex form into an `LSN`, or `nil` when the text is not a
    # valid position (missing slash, non-hex digits, or a half exceeding 32
    # bits — the split that would not round-trip through `to_s`).
    def self.parse?(text : String?) : LSN?
      return nil if text.nil? || text.empty?
      hi, sep, lo = text.partition('/')
      return nil if sep.empty? || hi.empty? || lo.empty?
      h = hi.to_u64?(16)
      l = lo.to_u64?(16)
      return nil unless h && l && h <= UInt32::MAX && l <= UInt32::MAX
      new((h << 32) | l)
    end

    def <=>(other : LSN) : Int32
      value <=> other.value
    end

    def to_u64 : UInt64
      value
    end

    # Renders the canonical `X/Y` upper-hex form PostgreSQL accepts back.
    def to_s(io : IO) : Nil
      io << (value >> 32).to_s(16).upcase << '/' << (value & 0xFFFF_FFFF_u64).to_s(16).upcase
    end
  end
end
