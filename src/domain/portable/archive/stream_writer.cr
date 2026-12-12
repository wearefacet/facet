# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "compress/zip"
require "file_utils"

module Facet
  module Domain
    module Portable
      module Archive
        # Streaming bundle writer — the export-side counterpart of
        # `DocumentSource`. A bundle written through a `StreamWriter` is
        # byte-layout identical to one written by `Archive.write`, but the
        # documents never pass through an in-memory set: the export hands
        # each row to a per-doctype sink as soon as the database yields it.
        #
        # The three output forms share one state machine: the tree is built
        # in a directory (the target itself for a directory output, a
        # scratch tree for zip and tarball), and `close` finalizes the
        # container. `discard` abandons the run and removes everything the
        # writer created — a failed export leaves no partial archive
        # behind, and a zip refusal (the format's 65,535-entry / 4 GiB
        # caps, enforced at finalize) leaves no file at all.
        #
        # The target is created lazily: a writer that receives nothing (an
        # export refused before the first write) creates nothing on disk.
        class StreamWriter
          enum Kind
            Directory
            Zip
            Tarball
          end

          getter path : String
          getter kind : Kind

          @tree : String?
          @shards : Hash(String, DocumentSource::ShardWriter)
          @closed : Bool = false
          @created_tree : Bool = false

          # Dispatches on `path` the same way `Archive.write` does: a
          # `.zip` suffix builds a zip, `.tar.gz`/`.tgz` a tarball, anything
          # else a directory tree.
          def initialize(path : String)
            @path = path
            @kind = if Archive.zip?(path) && !Dir.exists?(path)
                      Kind::Zip
                    elsif Archive.tarball?(path)
                      Kind::Tarball
                    else
                      Kind::Directory
                    end
            @shards = {} of String => DocumentSource::ShardWriter
          end

          # Writes the definition section (bundle metadata, domain document,
          # doctypes, views, role templates) into the tree. Call once,
          # before any document sink.
          def write_definitions(bundle : Bundle) : Nil
            check_open
            tree = ensure_tree
            Archive.write_definitions_to_dir(bundle, tree)
          end

          # Opens the JSONL shard sink for one qualified doctype and yields
          # it. Rows appended to the sink land under
          # `documents/{qualified}/NNNNN.jsonl`, at most
          # `DocumentSource::SHARD_LINES` per shard. Repeat calls for the
          # same doctype return the same sink, so rows can stream in several
          # passes without splitting shards unexpectedly.
          def each_doctype_sink(qualified : String, & : DocumentSource::ShardWriter ->) : Nil
            check_open
            tree = ensure_tree
            sink = @shards[qualified] ||= DocumentSource::ShardWriter.new(File.join(tree, "documents", qualified))
            yield sink
          end

          # Finalizes the container. Zip and tarball build the archive from
          # the tree and remove the scratch; a directory output is already
          # complete. The zip caps are enforced inside the finalize, before
          # the archive is opened — an overrun raises `Archive::Error`
          # naming tar.gz and leaves no archive file.
          def close : Nil
            return if @closed
            @closed = true
            close_sinks

            begin
              case @kind
              when .directory?
                # The tree is the target; nothing to finalize.
              when .zip?
                if tree = @tree
                  Archive.finalize_zip_tree(tree, @path)
                end
              when .tarball?
                if tree = @tree
                  Archive.finalize_tar_tree(tree, @path)
                end
              end
            ensure
              remove_scratch
            end
          end

          # Abandons the bundle: closes the sinks, removes the scratch, and
          # removes everything this writer created at the target path. A
          # directory output that pre-existed (an overwrite) keeps its
          # residue — the same behaviour a failed `Archive.write` shows.
          def discard : Nil
            return if @closed
            @closed = true
            close_sinks
            remove_scratch
            if @kind.directory?
              FileUtils.rm_r(@path) if @created_tree && Dir.exists?(@path)
            else
              File.delete?(@path)
            end
          end

          # ── Private ──────────────────────────────────────────────────

          private def check_open : Nil
            raise Error.new("The bundle writer is already closed") if @closed
          end

          private def close_sinks : Nil
            @shards.each_value(&.close)
            @shards.clear
          end

          # Creates the tree on first use: the target directory itself for
          # a directory output, a scratch tree for the container forms. A
          # pre-existing non-bundle directory is refused, the same guard
          # `Archive.write` applies.
          private def ensure_tree : String
            tree = @tree
            return tree if tree

            built = case @kind
                    when .directory?
                      Dir.mkdir_p(@path)
                      Archive.sanity_check_directory(@path)
                      @created_tree = true
                      @path
                    else
                      scratch = File.tempname("facet-domain-bundle")
                      Dir.mkdir_p(scratch)
                      scratch
                    end
            @tree = built
            built
          end

          # Removes the scratch tree of a container output. A directory
          # output's tree is the target — never removed here.
          private def remove_scratch : Nil
            return if @kind.directory?
            if tree = @tree
              FileUtils.rm_r(tree) if Dir.exists?(tree)
              @tree = nil
            end
          end
        end
      end
    end
  end
end
