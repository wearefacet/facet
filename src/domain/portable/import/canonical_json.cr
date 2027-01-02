# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../../util/canonical_json"

module Facet
  module Domain
    module Portable
      module Import
        # ── Helpers — canonical JSON ─────────────────────────────────────

        # Two contents are identical when their canonical JSON forms
        # match. The canonical form strips key ordering so an unnecessary
        # diff is never produced. The package upgrade's drift check
        # compares live vs packaged content through it too.
        def self.content_identical?(a : JSON::Any, b : JSON::Any) : Bool
          canonical_json(a) == canonical_json(b)
        end

        # Canonicalises JSON for stable comparison. Crystal's
        # `JSON::Any#to_json` is deterministic for a given tree; we
        # sort Hash keys at each level so nested object ordering does
        # not produce a false diff.
        private def self.canonical_json(value : JSON::Any) : String
          Facet::Util::CanonicalJson.encode(value)
        end
      end
    end
  end
end
