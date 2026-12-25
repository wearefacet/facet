# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./store"
require "./uploader"

module Facet
  module Artifact
    # Byte serving for artifact downloads.
    #
    # `Serve` writes an artifact's bytes to an HTTP response. It has no
    # route knowledge: the caller resolves the grant and the artifact row,
    # then hands over the request env. `Routes` (the `GET /A/:gid` serve
    # route) is the only caller today.
    #
    # Responsibilities:
    #
    # - the mandatory response-hardening headers (`doc/backend/artifact.md`
    #   → Response hardening)
    # - `Content-Disposition` attachment/inline gating by MIME type
    # - HTTP range requests (`206 Partial Content`) when the storage IO is
    #   seekable, a full-body `200` response otherwise
    module Serve
      # Streams an artifact's bytes to the response with the mandatory
      # response-hardening header set and `Content-Disposition` gating by
      # MIME type. Supports HTTP range requests on both storage backends:
      # the byte window is passed to the uploader (`Uploader.stream`), which
      # sends it as an S3 server-side `Range` on S3 and applies `seek` on the
      # filesystem. Nothing is buffered whole — the download keeps a flat
      # heap at any object size.
      def self.stream_artifact(env, artifact : Facet::Artifact::Store::Artifact) : Nil
        # Mandatory response headers — see `doc/backend/artifact.md` →
        # Response hardening.
        env.response.headers["X-Content-Type-Options"] = "nosniff"
        env.response.headers["Content-Security-Policy"] = "default-src 'none'; img-src 'self'; media-src 'self'"
        env.response.headers["Cache-Control"] = "private, no-store"
        env.response.headers["Accept-Ranges"] = "bytes"
        env.response.headers["Content-Type"] = artifact.mime_type

        # Filename for Content-Disposition — quote and escape per RFC 6266.
        inline = Facet::Artifact::Uploader.inline_mime?(artifact.mime_type)
        env.response.headers["Content-Disposition"] = content_disposition(artifact.filename, inline: inline)

        # Resolve the byte window from the `Range: bytes=START-END` header
        # against the artifact row's size. A malformed or unsatisfiable
        # range is ignored and the full body is served with `200 OK`.
        total = artifact.size
        range_header = env.request.headers["Range"]?
        window = range_header.try { |h| parse_range(h, total) }

        begin
          if range = window
            start_pos, end_pos = range
            env.response.status_code = 206
            env.response.headers["Content-Range"] = "bytes #{start_pos}-#{end_pos}/#{total}"
            env.response.headers["Content-Length"] = (end_pos - start_pos + 1).to_s
            Facet::Artifact::Uploader.stream(
              artifact.path, env.response,
              offset: start_pos, length: end_pos - start_pos + 1,
            )
          else
            env.response.status_code = 200
            env.response.headers["Content-Length"] = total.to_s
            Facet::Artifact::Uploader.stream(artifact.path, env.response)
          end
        rescue Facet::Artifact::Uploader::ObjectNotFound
          # The row exists but the object was never written (or was pruned).
          # Headers are already set — reset to a clean JSON 404.
          env.response.status_code = 404
          env.response.content_type = "application/json"
          env.response.headers.delete("Content-Range")
          env.response.headers.delete("Content-Length")
          env.response.print({error: "Not Found"}.to_json)
        end
      end

      # Parses a `Range: bytes=…` header against `total`. Returns
      # `{start, end}` (inclusive end), or `nil` when the range is
      # malformed or unsatisfiable. Honours `bytes=START-` (until EOF)
      # and `bytes=-N` (last N bytes, per the spec).
      private def self.parse_range(header : String, total : Int64) : {Int64, Int64}?
        return nil if total == 0

        match = header.match(/^bytes=(\d*)-(\d*)$/)
        return nil unless match

        start_str = match[1]
        end_str = match[2]

        start_pos : Int64
        end_pos : Int64

        if start_str.empty?
          # `bytes=-N` → last N bytes
          return nil if end_str.empty?
          n = end_str.to_i64
          return nil if n == 0
          start_pos = {total - n, 0_i64}.max
          end_pos = total - 1
        elsif end_str.empty?
          # `bytes=START-` → from START to EOF
          start_pos = start_str.to_i64
          end_pos = total - 1
        else
          start_pos = start_str.to_i64
          end_pos = {end_str.to_i64, total - 1}.min
        end

        return nil if start_pos > end_pos || start_pos >= total
        {start_pos, end_pos}
      rescue ArgumentError
        nil
      end

      # Builds the `Content-Disposition` value per RFC 6266. The ASCII
      # `filename` fallback replaces control characters (CR/LF included)
      # and the quote/backslash pair so a crafted upload name can never
      # break the header; a non-ASCII name also gets the RFC 5987
      # `filename*` form.
      private def self.content_disposition(name : String, *, inline : Bool) : String
        kind = inline ? "inline" : "attachment"
        value = %(#{kind}; filename="#{escape_filename(name)}")
        unless name.ascii_only?
          value += "; filename*=UTF-8''#{rfc5987_encode(name)}"
        end
        value
      end

      # Escapes a filename for the quoted `filename` parameter. Replaces
      # control characters and the quote/backslash pair with `_`.
      private def self.escape_filename(name : String) : String
        name.gsub(/[\x00-\x1f\x7f"\\]/, "_")
      end

      # RFC 5987 percent-encoding: `attr-char` passes through, everything
      # else is `%XX` (uppercase hex).
      private def self.rfc5987_encode(name : String) : String
        String.build do |io|
          name.each_byte do |byte|
            if (byte >= 0x61_u8 && byte <= 0x7a_u8) || (byte >= 0x41_u8 && byte <= 0x5a_u8) ||
               (byte >= 0x30_u8 && byte <= 0x39_u8) || RFC5987_ATTR_CHARS.includes?(byte)
              io.write_byte(byte)
            else
              io << '%'
              io << byte.to_s(16).upcase.rjust(2, '0')
            end
          end
        end
      end

      # RFC 5987 `attr-char` punctuation (alphanumerics are handled inline).
      RFC5987_ATTR_CHARS = "!#$&+-.^_`|~".to_slice
    end
  end
end
