# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "file"
require "../config"
require "../util/yaml_tag"
require "./error"

module Facet
  module Package
    # Bounded reads for package metadata files.
    module Metadata
      CHUNK_BYTES = 65_536

      # Reads one metadata file without holding more than `max_bytes`.
      def self.read_file(
        path : String,
        max_bytes : Int64 = Config.instance.packages.metadata_max_bytes,
      ) : String
        File.open(path, "rb") do |io|
          read(io, path, max_bytes)
        end
      rescue File::NotFoundError
        raise Error.new("#{path}: file does not exist")
      end

      # Reads an IO stream into a String with a hard byte cap.
      def self.read(io : IO, path : String, max_bytes : Int64) : String
        buffer = Bytes.new(CHUNK_BYTES)
        total = 0_i64
        String.build do |builder|
          loop do
            read = io.read(buffer)
            break if read == 0
            total += read
            if total > max_bytes
              raise Error.new("#{path}: metadata exceeds the cap of #{max_bytes} bytes")
            end
            builder.write(buffer[0, read])
          end
        end
      end

      # The standard `!read_file` jail, with a bounded sidecar read.
      struct ReadFileTag < Util::YamlTag::Handler
        def tag : String
          "!read_file"
        end

        def expand(node : YAML::Nodes::Scalar, ctx : Util::YamlTag::Context) : String
          base_dir = ctx.base_dir
          unless base_dir
            raise Util::YamlTag::ExpandError.new(
              ctx.source_file,
              "!read_file requires a file context — it cannot be used in in-memory YAML"
            )
          end
          Metadata.read_file(resolve_target(node.value, base_dir, ctx.source_file))
        end

        private def resolve_target(ref : String, base_dir : String, source_file : String?) : String
          if ref.empty?
            raise Util::YamlTag::ExpandError.new(source_file, "!read_file referenced an empty path")
          end
          if ::Path.new(ref).absolute?
            raise Util::YamlTag::ExpandError.new(
              source_file,
              "!read_file '#{ref}' is absolute — only relative paths are allowed"
            )
          end
          ::Path.new(ref).parts.each do |part|
            if part == ".."
              raise Util::YamlTag::ExpandError.new(
                source_file,
                "!read_file '#{ref}' escapes the YAML directory (contains '..')"
              )
            end
          end

          root = ::File.realpath(base_dir) rescue base_dir
          candidate = ::File.expand_path(::File.join(base_dir, ref))
          canonical = begin
            ::File.realpath(candidate)
          rescue ::File::NotFoundError
            candidate
          end
          unless canonical.starts_with?(root + ::File::SEPARATOR) || canonical == root
            raise Util::YamlTag::ExpandError.new(
              source_file,
              "!read_file '#{ref}' escapes the YAML directory #{root}"
            )
          end
          unless ::File.file?(canonical)
            raise Util::YamlTag::ExpandError.new(
              source_file,
              "!read_file '#{ref}' not found (resolved to #{canonical})"
            )
          end
          canonical
        end
      end
    end
  end
end
