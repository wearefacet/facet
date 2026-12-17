# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Util
    # Shared bare-hostname helpers. A stored hostname has no scheme, port,
    # path, or wildcard characters.
    module Hostname
      PATTERN    = /\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z/
      MAX_LENGTH = 253

      def self.valid?(value : String) : Bool
        return false if value.empty? || value.size > MAX_LENGTH
        PATTERN.matches?(value)
      end

      # Normalizes a configured URL-or-host value to a bare lowercase
      # hostname: scheme, path, port, and one trailing dot are stripped.
      def self.normalize(raw : String) : String
        host = raw.strip.downcase
        host = host.sub(/^https?:\/\//, "")
        host = host.split('/', 2)[0]
        host = host.split(':', 2)[0]
        host = host[0...-1] if host.ends_with?('.') && host.size > 1
        host
      end
    end
  end
end
