# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Doctype
    # Field type for UTF‑8 text values. Validation (length bounds and
    # pattern) is shared with `LongTextType` through `TextType`.
    class StringType < TextType
      register_type "string"
    end
  end
end
