# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "file_utils"
require "./archive"

module Facet
  module Domain
    module Portable
      # A lazy document source backed by a temporary bundle tree. Export and
      # publish fill the tree in bounded batches; readers then stream it
      # through the normal archive shard decoder. `close` removes the tree.
      #
      # The array accessors retain one explicitly requested doctype as an
      # overlay. Existing in-memory callers can therefore edit that doctype
      # without changing the lazy path used by archive writers and imports.
      class SpoolDocumentSource < Archive::DocumentSource::Directory
        @overlays = {} of String => Array(Archive::DocumentEntry)
        @format_version : Int32
        @document_entry_bytes : Int64
        @spool_root : String
        @spool_closed : Bool = false

        def initialize(root : String, scratch_root : String, format_version : Int32 = Archive::FORMAT_VERSION)
          super(root, format_version, scratch_root)
          @format_version = format_version
          @document_entry_bytes = Archive.max_document_entry_bytes
          @spool_root = scratch_root
        end

        def each_doctype(& : String ->) : Nil
          return if @spool_closed
          seen = Set(String).new
          if Dir.exists?(@root)
            Dir.children(@root).sort!.each do |child|
              next unless Dir.exists?(File.join(@root, child))
              seen << child
              if overlay = @overlays[child]?
                yield child unless overlay.empty?
              else
                yield child
              end
            end
          end
          @overlays.keys.sort!.each do |qualified|
            next if seen.includes?(qualified)
            overlay = @overlays[qualified]
            yield qualified unless overlay.empty?
          end
        end

        def doctypes : Array(String)
          result = [] of String
          each_doctype { |qualified| result << qualified }
          result
        end

        # Calls the archive decoders directly. Forwarding this callback through
        # `Directory#each_document` triggers nested-block compiler errors in
        # Crystal 1.22.
        def each_document(qualified : String, & : Archive::DocumentEntry ->) : Nil
          return if @spool_closed
          if overlay = @overlays[qualified]?
            overlay.each { |document| yield document }
            return
          end

          dir = File.join(@root, qualified)
          return unless Dir.exists?(dir)
          files = Dir.children(dir).sort!
          if files.any?(&.ends_with?(Archive::DocumentSource::SHARD_EXTENSION))
            files.each do |file|
              next unless file.ends_with?(Archive::DocumentSource::SHARD_EXTENSION)
              path = File.join(dir, file)
              File.open(path, "r") do |io|
                Archive::DocumentSource.read_shard(io, path, @document_entry_bytes) { |document| yield document }
              end
            end
          else
            extension = Archive::DocumentSource.entry_extension(@format_version)
            files.each do |file|
              next unless file.ends_with?(extension)
              path = File.join(dir, file)
              entry = if @format_version >= Archive::FORMAT_VERSION
                        Archive.read_entry_yaml(path, @document_entry_bytes)
                      else
                        Archive.read_entry_json(path, @document_entry_bytes)
                      end
              yield Archive::DocumentEntry.new(File.basename(file, extension), entry, file)
            end
          end
        end

        def [](qualified : String) : Array(Archive::DocumentEntry)
          @overlays[qualified] ||= begin
            rows = [] of Archive::DocumentEntry
            each_document(qualified) { |document| rows << document }
            rows
          end
        end

        def []?(qualified : String) : Array(Archive::DocumentEntry)?
          doctypes.includes?(qualified) ? self[qualified] : nil
        end

        def size : Int32
          count = 0
          each_doctype do |qualified|
            each_document(qualified) { count += 1 }
          end
          count
        end

        def to_hash : Hash(String, Array(Archive::DocumentEntry))
          result = {} of String => Array(Archive::DocumentEntry)
          each_doctype { |qualified| result[qualified] = self[qualified] }
          result
        end

        def close : Nil
          return if @spool_closed
          @overlays.clear
          FileUtils.rm_r(@spool_root) if Dir.exists?(@spool_root)
          @spool_closed = true
        end

        # Removes a failed writer's tree even when `discard` itself raises.
        def self.discard_spool(writer : Archive::StreamWriter, spool_root : String) : Nil
          begin
            writer.discard
          ensure
            FileUtils.rm_r(spool_root) if Dir.exists?(spool_root)
          end
        end

        # Best-effort backstop only. Callers must close the bundle to get
        # deterministic cleanup.
        def finalize : Nil
          close
        rescue
        end
      end
    end
  end
end
