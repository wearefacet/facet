# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Domain
    module Portable
      module Archive
        # Hard limits for one archive read. The class properties allow a
        # caller or a spec to replace the concern-level defaults.
        class_property max_expanded_bytes : Int64 = 1_073_741_824_i64
        class_property max_entries : Int32 = 100_000
        class_property max_metadata_bytes : Int64 = 16_777_216_i64
        class_property max_document_entry_bytes : Int64 = 8_388_608_i64
      end
    end
  end
end
