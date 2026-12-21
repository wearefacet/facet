# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "compress/zip"
require "file_utils"
require "json"

module Facet
  module Domain
    module Portable
      module Archive
        # Streaming, lazy access to the `documents/` section of a bundle.
        #
        # `Archive.read` keeps every definition entry in memory (they are
        # small) but hands the documents out through a `DocumentSource`: the
        # reader never parses a document row until the caller asks for it,
        # and rows are yielded one at a time. A one-million-row bundle reads
        # with flat memory.
        #
        # Two on-disk layouts exist under `documents/{qualified}/`:
        #
        # * one file per document (`{doc_id}.yml`, or `.json` in a legacy
        #   `format_version: 1` bundle) — readable forever;
        # * JSONL shards (`00000.jsonl`, …) — one
        #   `{"id", "content", "meta"}` object per line, at most
        #   `SHARD_LINES` lines per shard, lines ordered by document id.
        #   This is what the writer emits since the sharded layout landed.
        #
        # A doctype directory that holds both kinds is refused with
        # `Archive::Error` naming the directory — the two layouts are never
        # mixed. See `doc/backend/portable-domains.md` → Bundle layout.
        module DocumentSource
          # Extension of a JSONL shard file.
          SHARD_EXTENSION = ".jsonl"

          # Maximum number of document lines per JSONL shard. The writer
          # rolls to the next shard (`00001.jsonl`, …) when the count is
          # reached; the reader accepts shards of any size.
          SHARD_LINES = 10_000

          # Yields the qualified doctype ids (`crm.Company`) that carry at
          # least one document, sorted where the layout defines an order.
          abstract def each_doctype(& : String ->) : Nil

          # Yields every document of one qualified doctype, one at a time,
          # in the layout's stored order (id order for shards written by
          # Facet). May be called repeatedly; each call re-reads.
          abstract def each_document(qualified : String, & : Archive::DocumentEntry ->) : Nil

          # The qualified doctype ids that carry at least one document.
          abstract def doctypes : Array(String)

          # Releases held resources: an open zip handle, or a tarball's
          # scratch extraction directory. Idempotent; a no-op for sources
          # that hold nothing.
          def close : Nil
          end

          # True when at least one doctype carries a document.
          def present? : Bool
            !doctypes.empty?
          end

          # Inverse of `present?` — the shape `Hash#empty?` gave callers
          # before the source abstraction existed.
          def empty? : Bool
            doctypes.empty?
          end

          # Total number of documents across every doctype. Streams the
          # rows (a directory source re-reads nothing into memory).
          def size : Int32
            count = 0
            each_doctype do |qualified|
              each_document(qualified) { count += 1 }
            end
            count
          end

          # Alias of `size` — the bulk import's merge cap reads the count
          # before materializing anything.
          def count : Int32
            size
          end

          # The qualified doctype ids — the `Hash#keys` shape callers used
          # when `documents` was a plain hash.
          def keys : Array(String)
            doctypes
          end

          # Materializes one doctype's documents into an array. The
          # per-doctype form of the old hash access.
          def [](qualified : String) : Array(Archive::DocumentEntry)
            rows = [] of Archive::DocumentEntry
            each_document(qualified) { |doc| rows << doc }
            rows
          end

          # `nil` when the doctype carries no documents — the `Hash#[]?`
          # shape callers used when `documents` was a plain hash.
          def []?(qualified : String) : Array(Archive::DocumentEntry)?
            doctypes.includes?(qualified) ? self[qualified] : nil
          end

          # Materializes every document into the hash shape. The helper for
          # callers that legitimately hold everything in memory (publish,
          # package install — small row sets by contract). The bulk import
          # and the CLI never call it.
          def to_hash : Hash(String, Array(Archive::DocumentEntry))
            result = {} of String => Array(Archive::DocumentEntry)
            each_doctype do |qualified|
              rows = [] of Archive::DocumentEntry
              each_document(qualified) { |doc| rows << doc }
              result[qualified] = rows
            end
            result
          end

          # ── Implementations ───────────────────────────────────────────

          # The documents section of a definition-only bundle (and of an
          # export built in memory before any document was captured).
          class Empty
            include DocumentSource

            def each_doctype(& : String ->) : Nil
            end

            def each_document(qualified : String, & : Archive::DocumentEntry ->) : Nil
            end

            def doctypes : Array(String)
              [] of String
            end
          end

          # An in-memory documents map — the shape `Domain::Publish`,
          # `Package::Install`, and the export service build directly.
          # `[` returns the live array so a caller can append to it, the
          # same mutation the old `Hash` field allowed.
          class Memory
            include DocumentSource

            @hash : Hash(String, Array(Archive::DocumentEntry))

            def initialize(hash : Hash(String, Array(Archive::DocumentEntry)))
              @hash = hash
            end

            def each_doctype(& : String ->) : Nil
              @hash.each do |qualified, docs|
                next if docs.empty?
                yield qualified
              end
            end

            def each_document(qualified : String, & : Archive::DocumentEntry ->) : Nil
              (@hash[qualified]? || Array(Archive::DocumentEntry).new).each do |doc|
                yield doc
              end
            end

            def doctypes : Array(String)
              @hash.keys.select { |qualified| !@hash[qualified].empty? }
            end

            def size : Int32
              @hash.values.sum(&.size)
            end

            def [](qualified : String) : Array(Archive::DocumentEntry)
              @hash[qualified]
            end

            def []?(qualified : String) : Array(Archive::DocumentEntry)?
              @hash[qualified]?
            end

            def to_hash : Hash(String, Array(Archive::DocumentEntry))
              @hash
            end
          end

          # The `documents/` directory of an on-disk bundle. `scratch_root`
          # is set when the tree came out of a tarball extraction: `close`
          # then removes the scratch directory, so the reader's temp tree
          # lives exactly as long as the source.
          class Directory
            include DocumentSource

            getter root : String

            @scratch_root : String?
            @closed : Bool = false

            def initialize(
              @root : String,
              @format_version : Int32,
              @scratch_root : String? = nil,
              @document_entry_bytes : Int64 = Archive.max_document_entry_bytes,
            )
              check_layout if Dir.exists?(@root)
            end

            def each_doctype(& : String ->) : Nil
              return if @closed
              return unless Dir.exists?(@root)
              Dir.children(@root).sort!.each do |child|
                next unless Dir.exists?(File.join(@root, child))
                yield child
              end
            end

            def each_document(qualified : String, & : Archive::DocumentEntry ->) : Nil
              return if @closed
              dir = File.join(@root, qualified)
              return unless Dir.exists?(dir)
              files = Dir.children(dir).sort!
              if files.any?(&.ends_with?(SHARD_EXTENSION))
                files.each do |file|
                  next unless file.ends_with?(SHARD_EXTENSION)
                  path = File.join(dir, file)
                  File.open(path, "r") do |io|
                    DocumentSource.read_shard(io, path, @document_entry_bytes) { |doc| yield doc }
                  end
                end
              else
                ext = DocumentSource.entry_extension(@format_version)
                files.each do |file|
                  next unless file.ends_with?(ext)
                  path = File.join(dir, file)
                  entry = if @format_version >= Archive::FORMAT_VERSION
                            Archive.read_entry_yaml(path, @document_entry_bytes)
                          else
                            Archive.read_entry_json(path, @document_entry_bytes)
                          end
                  yield Archive::DocumentEntry.new(File.basename(file, ext), entry, file)
                end
              end
            end

            def doctypes : Array(String)
              result = [] of String
              each_doctype { |qualified| result << qualified }
              result
            end

            def close : Nil
              return if @closed
              @closed = true
              if scratch = @scratch_root
                FileUtils.rm_r(scratch) if Dir.exists?(scratch)
              end
            end

            # Refuses a doctype directory that carries both per-file
            # entries and JSONL shards — the two layouts never mix.
            private def check_layout : Nil
              Dir.children(@root).sort!.each do |child|
                dir = File.join(@root, child)
                next unless Dir.exists?(dir)
                files = Dir.children(dir)
                has_shards = files.any?(&.ends_with?(SHARD_EXTENSION))
                ext = DocumentSource.entry_extension(@format_version)
                has_entries = files.any?(&.ends_with?(ext))
                next unless has_shards && has_entries
                raise Archive::Error.new(
                  "#{dir}: holds both per-file document entries (*.#{ext.lchop(".")}) " \
                  "and JSONL shards (*#{SHARD_EXTENSION}) — the two document layouts cannot be mixed"
                )
              end
            end
          end

          # The `documents/` section of a `.zip` bundle, read in place:
          # every shard or entry file is opened directly from the archive
          # through the zip central directory — no scratch extraction, no
          # full-tree parse. The zip handle opens lazily on first use and
          # closes with the source.
          class Zip
            include DocumentSource

            @zip_path : String
            @format_version : Int32
            @zip : Compress::Zip::File?
            @groups : Hash(String, Array(Compress::Zip::File::Entry))?
            @closed : Bool = false
            @expanded_sizes : Hash(String, Int64)?

            def initialize(
              @zip_path : String,
              @format_version : Int32,
              @document_entry_bytes : Int64 = Archive.max_document_entry_bytes,
              @expanded_sizes : Hash(String, Int64)? = nil,
            )
            end

            def each_doctype(& : String ->) : Nil
              return if @closed
              groups.keys.sort!.each do |qualified|
                yield qualified
              end
            end

            def each_document(qualified : String, & : Archive::DocumentEntry ->) : Nil
              return if @closed
              entries = groups[qualified]?
              return if entries.nil?
              entries.each do |zip_entry|
                name = zip_entry.filename.gsub('\\', '/')
                display = "#{@zip_path}!#{name}"
                zip_entry.open do |raw_io|
                  expected = @expanded_sizes.try(&.[name]?)
                  io = expected ? Archive::LimitedIO.new(raw_io, expected, display, "archive entry") : raw_io
                  if name.ends_with?(SHARD_EXTENSION)
                    DocumentSource.read_shard(io, display, @document_entry_bytes) { |doc| yield doc }
                  else
                    ext = DocumentSource.entry_extension(@format_version)
                    entry = if @format_version >= Archive::FORMAT_VERSION
                              Archive.read_entry_yaml(io, display, @document_entry_bytes)
                            else
                              Archive.read_entry_json(io, display, @document_entry_bytes)
                            end
                    yield Archive::DocumentEntry.new(File.basename(name, ext), entry, File.basename(name))
                  end
                end
              end
            end

            def doctypes : Array(String)
              return [] of String if @closed
              groups.keys
            end

            def close : Nil
              return if @closed
              @closed = true
              @zip.try(&.close)
              @zip = nil
            end

            # Groups the archive's file entries by their
            # `documents/{qualified}/` prefix, and refuses a doctype
            # directory that carries both per-file entries and JSONL
            # shards. Directory entries are ignored.
            private def groups : Hash(String, Array(Compress::Zip::File::Entry))
              cached = @groups
              return cached if cached
              result = {} of String => Array(Compress::Zip::File::Entry)
              zip_handle.entries.each do |entry|
                next if entry.dir?
                name = entry.filename.gsub('\\', '/')
                next unless name.starts_with?("documents/")
                rest = name["documents/".size..]
                slash = rest.index('/')
                next if slash.nil? || slash.zero?
                qualified = rest[0...slash]
                file = rest[(slash + 1)..]
                next if file.empty?
                (result[qualified] ||= [] of Compress::Zip::File::Entry) << entry
              end
              result.each_value do |entries|
                entries.sort_by!(&.filename.gsub('\\', '/'))
              end
              check_layout(result)
              @groups = result
              result
            end

            private def zip_handle : Compress::Zip::File
              @zip ||= Compress::Zip::File.new(@zip_path)
            end

            private def check_layout(groups : Hash(String, Array(Compress::Zip::File::Entry))) : Nil
              ext = DocumentSource.entry_extension(@format_version)
              groups.each do |qualified, entries|
                names = entries.map(&.filename.gsub('\\', '/'))
                has_shards = names.any?(&.ends_with?(SHARD_EXTENSION))
                has_entries = names.any?(&.ends_with?(ext))
                next unless has_shards && has_entries
                raise Archive::Error.new(
                  "#{@zip_path}!documents/#{qualified}: holds both per-file document entries " \
                  "(*.#{ext.lchop(".")}) and JSONL shards (*#{SHARD_EXTENSION}) — " \
                  "the two document layouts cannot be mixed"
                )
              end
            end
          end

          # ── JSONL shard decoding ──────────────────────────────────────

          # Reads one JSONL shard from `io`, yielding one `DocumentEntry`
          # per non-blank line. Each line stops at `limit` bytes before JSON
          # parsing. A malformed or over-limit line raises `Archive::Error`
          # naming the shard and the 1-based line number.
          def self.read_shard(
            io : IO,
            display_path : String,
            limit : Int64 = Archive.max_document_entry_bytes,
            & : Archive::DocumentEntry ->
          ) : Nil
            if limit < 0 || limit > Int32::MAX - 2
              raise ArgumentError.new("Document entry byte limit is outside the supported range")
            end
            read_limit = limit.to_i + 2
            file = File.basename(display_path)
            line_number = 0
            loop do
              raw_line = io.gets('\n', limit: read_limit, chomp: false)
              break unless raw_line
              line_number += 1
              line = raw_line.chomp
              if line.bytesize.to_i64 > limit
                raise Archive::Error.new(
                  "#{display_path}: line #{line_number}: document entry exceeds the #{limit}-byte limit"
                )
              end

              stripped = line.strip
              next if stripped.empty?
              parsed = begin
                JSON.parse(stripped)
              rescue ex : JSON::ParseException
                raise Archive::Error.new("#{display_path}: line #{line_number}: #{ex.message}")
              end
              hash = parsed.as_h?
              unless hash
                raise Archive::Error.new(
                  "#{display_path}: line #{line_number}: the shard line must be a JSON object " \
                  "with id, content, and meta"
                )
              end
              id = hash["id"]?.try(&.as_s?)
              unless id
                raise Archive::Error.new(
                  "#{display_path}: line #{line_number}: the shard line is missing a string id"
                )
              end
              content = hash["content"]? || JSON::Any.new(nil)
              meta = hash["meta"]? || JSON::Any.new(nil)
              yield Archive::DocumentEntry.new(id, Archive::Entry.new(content, meta), file, line_number)
            end
          end

          # Writes JSONL shards under `documents/{qualified}/`: at most
          # `SHARD_LINES` document lines per shard file, named
          # `00000.jsonl`, `00001.jsonl`, …. The buffer holds one shard at
          # a time — memory stays flat at any row count.
          class ShardWriter
            @index : Int32 = 0
            @lines : Int32 = 0
            @io : File?
            @written : Int32 = 0

            def initialize(dir : String)
              Dir.mkdir_p(dir)
              @dir = dir
            end

            # Appends one document as a single JSON line. The document's
            # own position in the call sequence is the shard order — the
            # export streams rows in id order, so a shard set written by
            # Facet is ordered by id.
            def write(entry : Archive::DocumentEntry) : Nil
              open_shard
              io = @io
              return unless io
              io << "{\"id\":"
              entry.id.to_json(io)
              io << ",\"content\":"
              entry.entry.content.to_json(io)
              io << ",\"meta\":"
              entry.entry.meta.to_json(io)
              io << "}\n"
              @lines += 1
              @written += 1
              close_shard if @lines >= SHARD_LINES
            end

            # Closes the open shard, if any. A doctype that received no
            # documents writes no file at all.
            def close : Nil
              close_shard
            end

            def written : Int32
              @written
            end

            private def open_shard : Nil
              return if @io
              @io = File.open(File.join(@dir, shard_name), "w")
              @lines = 0
            end

            private def close_shard : Nil
              @io.try(&.close)
              @io = nil
              @index += 1
            end

            private def shard_name : String
              "#{@index.to_s.rjust(5, '0')}#{SHARD_EXTENSION}"
            end
          end

          # ── Shared helpers ────────────────────────────────────────────

          # File extension of a per-file document entry for the given
          # bundle format version — `.yml` for v2+, `.json` for the legacy
          # v1.
          def self.entry_extension(format_version : Int32) : String
            format_version >= Archive::FORMAT_VERSION ? ".yml" : ".json"
          end
        end
      end
    end
  end
end
