# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "digest"
require "file"

require "./manifest"
require "./metadata"

module Facet
  module Package
    # The `CHECKSUMS` file of a package — a sha256 manifest of every file
    # in the package tree.
    #
    # Format: one line per file, `<sha256-hex>` then two spaces then the
    # path relative to the package root, forward slashes, sorted by path.
    # The format matches coreutils `sha256sum --tag`-less text output, so
    # an operator can cross-check a package by hand:
    #
    # ```text
    # 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08  package.yml
    # ```
    #
    # `CHECKSUMS` does not list itself (a file cannot carry its own
    # digest). Everything else in the tree is listed — the file is the
    # integrity surface the detached signature (registry phase) signs.
    module Checksums
      FILE_NAME = "CHECKSUMS"

      # Glob options for every package-tree walk: the platform defaults
      # plus `DotFiles`. Without it a glob skips `.well-known/` and the
      # other dot entries, and a packaged app would ship files that are
      # neither checksummed nor installed.
      GLOB_MATCH = File::MatchOptions.glob_default | File::MatchOptions::DotFiles

      # One entry: package-relative path (forward slashes) and digest.
      record Line, path : String, digest : String

      # Computes the entries for the package tree at `root`, sorted by
      # path. Excludes `CHECKSUMS` itself.
      def self.compute(root : String) : Array(Line)
        Dir.glob(File.join(root, "**", "*"), match: GLOB_MATCH)
          .select { |path| File.file?(path) && File.basename(path) != FILE_NAME }
          .sort!
          .map do |path|
            relative = path[root.size..].lstrip('/')
            Line.new(relative, file_digest(path))
          end
      end

      # Renders entries as the file content (newline-terminated lines).
      def self.render(lines : Array(Line)) : String
        String.build do |io|
          lines.each do |line|
            io << line.digest << "  " << line.path << '\n'
          end
        end
      end

      # Computes and writes `CHECKSUMS` into the package tree at `root`.
      # Returns the written content.
      def self.write(root : String) : String
        content = render(compute(root))
        File.write(File.join(root, FILE_NAME), content)
        content
      end

      # Reads `root/CHECKSUMS`. Raises `Error` when the file is missing
      # or a line is malformed.
      def self.read(root : String) : Array(Line)
        path = File.join(root, FILE_NAME)
        unless File.file?(path)
          raise Error.new("#{FILE_NAME} is missing — not a built package (run facet package:build)")
        end
        parse(Metadata.read_file(path))
      end

      # Parses `CHECKSUMS` content. Raises `Error` naming the first bad
      # line.
      def self.parse(content : String) : Array(Line)
        lines = [] of Line
        content.each_line.with_index(1) do |raw, number|
          next if raw.empty?
          match = raw.match(/\A[0-9a-f]{64}  (.+)\z/)
          unless match
            raise Error.new("#{FILE_NAME}: line #{number}: expected '<sha256>  <path>' (two spaces), got: #{raw.inspect}")
          end
          lines << Line.new(match[1], raw[0, 64])
        end
        lines
      end

      # Verifies the package tree at `root` against its `CHECKSUMS`.
      # Collects every problem before raising, so one bad package
      # reports all of its damage, not just the first mismatch.
      def self.verify(root : String) : Nil
        listed = read(root)
        listed_map = listed.to_h { |line| {line.path, line.digest} }

        actual = compute(root)
        actual_map = actual.to_h { |line| {line.path, line.digest} }

        problems = [] of String
        listed_map.each do |path, digest|
          file = File.join(root, path)
          unless File.file?(file)
            problems << "listed file is missing: #{path}"
            next
          end
          actual_digest = actual_map[path]?
          if actual_digest.nil?
            # Listed and present, but `compute` skipped it — only
            # possible if the file was removed mid-verify.
            problems << "listed file is unreadable: #{path}"
          elsif actual_digest != digest
            problems << "checksum mismatch: #{path}"
          end
        end
        (actual_map.keys - listed_map.keys).each do |path|
          problems << "unlisted file present: #{path}"
        end

        unless problems.empty?
          raise Error.new("#{FILE_NAME} verification failed:\n  " + problems.join("\n  "))
        end
        nil
      end

      # The sha256 of one file, read in chunks — a packaged app's dist
      # build can be large, and the sheet must not load it whole.
      private def self.file_digest(path : String) : String
        digest = Digest::SHA256.new
        buffer = Bytes.new(65_536)
        File.open(path, "rb") do |f|
          while (read = f.read(buffer)) > 0
            digest.update(buffer[0, read])
          end
        end
        digest.final.hexstring
      end
    end
  end
end
