# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../config"
require "../error"

module Facet
  module Artifact
    # Shared byte budgets and error constructors for artifact HTTP intake.
    #
    # The upload cap (`artifact.max_upload_bytes`) bounds each uploaded file
    # part. A multipart request also carries its boundary, part headers, and
    # a `$content` part, so the whole-request cap adds the `$content` part
    # allowance and a fixed framing headroom on top of the file cap.
    module UploadLimits
      # Headroom for multipart boundary and part headers on top of the part
      # caps. Keeps a max-size file and a max-size `$content` part valid when
      # wrapped in multipart framing while bounding the total request body.
      MULTIPART_OVERHEAD_BYTES = 64_i64 * 1024

      # Maximum bytes of the `$content` JSON part in multipart document
      # intake.
      CONTENT_JSON_BYTES = 1024_i64 * 1024

      # Maximum bytes of the JSON body on the grant publish route.
      PUBLISH_JSON_BYTES = 64_i64 * 1024

      # Maximum bytes of the JSON body on the artifact purge route.
      PURGE_JSON_BYTES = 64_i64 * 1024

      # Maximum bytes of a JSON body on the artifact admin list surfaces.
      ADMIN_LIST_JSON_BYTES = 256_i64 * 1024

      def self.max_upload_bytes : Int64
        ::Facet::Config.instance.artifact.max_upload_bytes
      end

      # Whole-request cap for multipart intake carrying file parts capped at
      # `max_part_bytes` each and a `$content` part capped at
      # `max_content_bytes`.
      def self.multipart_request_bytes(max_part_bytes : Int64, max_content_bytes : Int64 = 0_i64) : Int64
        max_part_bytes + max_content_bytes + MULTIPART_OVERHEAD_BYTES
      end

      # The shared `413` response for an oversized upload.
      def self.payload_too_large(limit : Int64) : Facet::ServiceError
        Facet::ServiceError.new(413, "Upload exceeds the maximum allowed size (#{limit} bytes)")
      end
    end
  end
end
