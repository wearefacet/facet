# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Bundle archive for portable-domain import and export.
#
# One concept per file:
#
# - `bundle` — the bundle model, the format constants, and the entry records.
# - `document_source` — the streaming, lazy access to the `documents/`
#   section: per-file and JSONL shard layouts, directory and zip
#   implementations, the shard decoder and shard writer.
# - `limits`, `limited_io`, `expansion_budget`, and the container
#   preflights — the reader byte budgets, entry limits, and bounded archive IO.
# - `writer` — the directory, tarball, and zip writers, with the YAML emitter
#   and the zip-format caps.
# - `stream_writer` — the streaming bundle writer the export streams rows
#   through (definition section up front, one shard sink per doctype).
# - `reader` — the directory, tarball, and zip readers, with the archive IO
#   and slug helpers.
# - `yaml_encode` — the YAML to JSON conversion call point, backed by
#   `Util::YamlJson`.
#
# See `doc/backend/portable-domains.md`.

require "./archive/bundle"
require "./archive/limits"
require "./archive/limited_io"
require "./archive/expansion_budget"
require "./archive/document_source"
require "./archive/writer"
require "./archive/stream_writer"
require "./archive/tar_preflight"
require "./archive/zip_preflight"
require "./archive/reader"
require "./archive/yaml_encode"
