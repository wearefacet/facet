# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "compress/zip"
require "json"
require "yaml"
require "file"
require "file_utils"
require "../externalize"

module Facet
  module Domain
    module Portable
      module Archive
        # ── Writers ────────────────────────────────────────────────────────

        # The zip format's hard limits, enforced before any byte of the
        # archive is written. The stdlib `Compress::Zip::Writer` has no
        # zip64: the central directory counts entries in a `UInt16` and
        # carries `UInt32` offsets, so a 65,536th entry overflows *after*
        # the local headers are written and leaves a corrupt file behind.
        # Both are class properties so a spec can inject a small cap.
        class_property zip_max_entries : Int32 = 65_535
        class_property zip_max_bytes : UInt64 = 4_294_967_296

        # Writes the bundle to `path`. A path ending in `.zip` produces a
        # zip archive; `.tar.gz` (or `.tgz`) produces a tarball; any other
        # path is treated as a directory and created if absent. Returns
        # the absolute path written.
        #
        # Documents emit as JSONL shards (`documents/{qualified}/NNNNN.jsonl`),
        # streamed out of the bundle's `DocumentSource` — the writer never
        # materialises a document set in memory.
        def self.write(bundle : Bundle, path : String) : String
          if zip?(path) && !Dir.exists?(path)
            write_zip(bundle, path)
          elsif tarball?(path)
            write_tarball(bundle, path)
          else
            write_directory(bundle, path)
          end
          File.expand_path(path)
        end

        # Writes the bundle as a directory tree.
        private def self.write_directory(bundle : Bundle, path : String) : Nil
          Dir.mkdir_p(path)
          sanity_check_directory(path)
          write_definitions_to_dir(bundle, path)
          write_documents_to_dir(bundle, path)
        end

        # Writes the definition section — everything except `documents/` —
        # into an existing directory: `bundle.yml`, `domain.yml`,
        # `doctypes/`, `views/`, and `role_templates/` (only when the
        # export captured any — a bundle without the directory reads as an
        # empty set on import). Shared by the directory writer and the
        # streaming writer (`Archive::StreamWriter`). Public for that
        # caller; it is not a standalone entry point — documents are the
        # caller's responsibility.
        def self.write_definitions_to_dir(bundle : Bundle, dir : String) : Nil
          File.write(File.join(dir, "bundle.yml"), bundle_yml(bundle))
          write_entry(File.join(dir, "domain.yml"), bundle.domain, Externalize.domain_policy(bundle.domain.content))

          dt_dir = File.join(dir, "doctypes")
          Dir.mkdir_p(dt_dir)
          bundle.doctypes.each do |entry|
            write_entry(File.join(dt_dir, "#{entry[:doctype]}.yml"), entry[:entry], Externalize.doctype_policy(entry[:doctype]))
          end

          views = File.join(dir, "views")
          Dir.mkdir_p(views)
          bundle.document_views.each do |qualified, dviews|
            view_dir = File.join(views, qualified, "document_views")
            Dir.mkdir_p(view_dir)
            dviews.each do |dv|
              write_entry(File.join(view_dir, "#{dv[:kind]}.yml"), dv[:entry])
            end
          end
          bundle.collection_views.each do |qualified, cviews|
            next if cviews.empty?
            view_dir = File.join(views, qualified, "collection_views")
            Dir.mkdir_p(view_dir)
            cviews.each do |cv|
              write_entry(File.join(view_dir, "#{cv.slug}.yml"), cv.entry)
            end
          end

          return if bundle.role_templates.empty?
          role_templates_dir = File.join(dir, "role_templates")
          Dir.mkdir_p(role_templates_dir)
          bundle.role_templates.each do |rt|
            write_entry(File.join(role_templates_dir, "#{rt.name}.yml"), rt.entry)
          end
        end

        # Streams the bundle's documents into `dir/documents/` as JSONL
        # shards, one doctype directory at a time. Rows flow out of the
        # bundle's `DocumentSource` one at a time — memory stays flat at
        # any row count.
        private def self.write_documents_to_dir(bundle : Bundle, dir : String) : Nil
          documents_dir = File.join(dir, "documents")
          bundle.documents.each_doctype do |qualified|
            shards = DocumentSource::ShardWriter.new(File.join(documents_dir, qualified))
            begin
              bundle.documents.each_document(qualified) { |doc| shards.write(doc) }
            ensure
              shards.close
            end
          end
        end

        # Writes the bundle to a temp directory, then invokes the system
        # `tar` binary to produce a gzip tarball at `path`. The temp
        # directory is removed on completion. Unix-only by design (see
        # `doc/backend/portable-domains.md` → Tarball handling). A failed
        # tar run removes the partial tarball.
        private def self.write_tarball(bundle : Bundle, path : String) : Nil
          parent = File.dirname(File.expand_path(path))
          Dir.mkdir_p(parent)

          scratch = File.tempname("facet-domain-bundle")
          Dir.mkdir_p(scratch)
          begin
            write_definitions_to_dir(bundle, scratch)
            write_documents_to_dir(bundle, scratch)

            # `tar` runs in `scratch` so archive entries are relative.
            # `-czf` gzip-compresses; the destination is an absolute
            # path so the chdir does not change where the file lands.
            finalize_tar_tree(scratch, path)
          ensure
            FileUtils.rm_r(scratch) if Dir.exists?(scratch)
          end
        end

        # Writes the bundle as a zip archive. The bundle tree is built in
        # a temp directory (the same layout `write_directory` produces),
        # then every file is added to the archive under its path relative
        # to the tree root. Pure stdlib (`Compress::Zip::Writer`) — the
        # HTTP surface needs no external binary. The temp directory is
        # removed on completion.
        #
        # The entry count and the tree size are checked against the zip
        # caps *before* the archive is opened — the stdlib writer overflows
        # past 65,535 entries only after writing local headers, which
        # leaves a corrupt file. A writer exception removes the partial
        # archive, so a failed run never leaves a `.zip` on disk.
        private def self.write_zip(bundle : Bundle, path : String) : Nil
          parent = File.dirname(File.expand_path(path))
          Dir.mkdir_p(parent)

          scratch = File.tempname("facet-domain-bundle")
          Dir.mkdir_p(scratch)
          begin
            write_definitions_to_dir(bundle, scratch)
            write_documents_to_dir(bundle, scratch)

            finalize_zip_tree(scratch, path)
          ensure
            FileUtils.rm_r(scratch) if Dir.exists?(scratch)
          end
        end

        # Builds a zip archive at `path` from a finished bundle tree — the
        # caps check, the archive write, and the partial-file cleanup in
        # one step. Public for the streaming writer's finalize step.
        def self.finalize_zip_tree(tree : String, path : String) : Nil
          files = tree_files(tree)
          enforce_zip_caps(files.size, files.sum { |f| File.size(f).to_u64 }, path)

          begin
            Compress::Zip::Writer.open(path) do |zip|
              files.each do |file|
                relative = file[(tree.size + 1)..]
                zip.add(relative, File.open(file))
              end
            end
          rescue ex
            File.delete?(path)
            raise ex
          end
        end

        # Builds a tarball at `path` from a finished bundle tree, removing
        # the partial tarball when the run fails. Public for the streaming
        # writer's finalize step.
        def self.finalize_tar_tree(tree : String, path : String) : Nil
          begin
            run_tar(["-czf", File.expand_path(path), "."], tree, "tar")
          rescue ex
            File.delete?(path)
            raise ex
          end
        end

        # Refuses a zip output whose entry count or estimated size exceeds
        # the format's limits — tar.gz carries no such caps, so the error
        # names it as the way out. Runs before the archive is opened, so a
        # refusal leaves no file on disk.
        private def self.enforce_zip_caps(entry_count : Int32, total_bytes : UInt64, path : String) : Nil
          if entry_count > zip_max_entries
            raise Error.new(
              "#{path} would hold #{entry_count} entries; the zip format caps at #{zip_max_entries}. " \
              "Write a tar.gz bundle instead (facet domain:export --output <path>.tar.gz)."
            )
          end
          if total_bytes > zip_max_bytes
            raise Error.new(
              "#{path} would hold #{total_bytes} bytes; the zip format caps at 4 GiB. " \
              "Write a tar.gz bundle instead (facet domain:export --output <path>.tar.gz)."
            )
          end
        end

        # Every file under `root`, sorted, so the archive entry order is
        # deterministic across runs.
        private def self.tree_files(root : String) : Array(String)
          Dir.glob(File.join(root, "**", "*")).select { |p| File.file?(p) }.sort!
        end

        # Refuses to write into an existing directory that does not look
        # like a bundle. A stale directory from an interrupted run is fine
        # (no trailing guardrails prevent that). Public for the streaming
        # writer, which applies the same guard to its directory output.
        def self.sanity_check_directory(path : String) : Nil
          return unless Dir.exists?(path)
          # An empty directory is acceptable. Anything that looks like a
          # bundle (has `bundle.yml`) is acceptable (overwrite). A
          # non-empty directory without `bundle.yml` is rejected so we do
          # not silently clobber a user's working folder.
          return if Dir.empty?(path) || File.exists?(File.join(path, "bundle.yml"))
          raise Error.new("Refusing to overwrite non-bundle directory: #{path}")
        end

        # Serialises the bundle metadata as YAML. Hand-rolled rather than
        # via `to_yaml` so the field order is deterministic and the file
        # reads as a flat YAML document (no `---` markers, no nested
        # document preamble).
        #
        # String fields are emitted with `yaml_string`, which only quotes
        # when the value would otherwise be ambiguous to a YAML parser
        # (e.g. starts with a special character, looks like a number or
        # boolean). A simple value like `crm` renders as `crm`, not
        # `"crm"` — keeping the file reviewer-friendly.
        private def self.bundle_yml(bundle : Bundle) : String
          String.build do |io|
            io << "format_version: " << FORMAT_VERSION << '\n'
            io << "source_domain: " << yaml_string(bundle.source_domain) << '\n'
            io << "exported_at: " << yaml_string(bundle.exported_at) << '\n'
            io << "facet_version: " << yaml_string(bundle.facet_version) << '\n'
          end
        end

        # Returns `value` as a YAML-safe plain scalar, quoting only when
        # necessary. A string that starts with a reserved YAML character
        # (``: - ? { } [ ] , & * # ! | > ' \" % @ ` ``) or that parses as
        # something other than a string (number, boolean, null) is
        # double-quoted. Otherwise it is emitted unquoted and unescaped
        # for maximum readability.
        private def self.yaml_string(value : String) : String
          if value.empty? || needs_yaml_quoting?(value)
            value.inspect # Crystal String#inspect yields a Ruby-style "…" literal
          else
            value
          end
        end

        # True when `value` must be double-quoted to round-trip through a
        # YAML parser unambiguously. Covers: leading colons / dashes,
        # reserved-indicator characters at start, anything that parses as
        # a number / boolean / null / timestamp, and embedded newlines
        # (block scalars would otherwise require indentation).
        private def self.needs_yaml_quoting?(value : String) : Bool
          return true if value.empty?
          # Leading whitespace or reserved indicator chars.
          first = value[0]
          return true if first.in?("-?:,[]{}#&*!|>'\"%@`")
          return true if value[0]? == ' '
          return true if value.includes?('\n')
          # Looks-like-a-number / boolean / null.
          case value.downcase
          when "true", "false", "yes", "no", "on", "off", "null", "~", ""
            return true
          end
          # Integer, float, or timestamp pattern.
          return true if value.matches?(/^[-+]?\d+$/)
          return true if value.matches?(/^[-+]?(\d+\.\d*|\.\d+)([eE][-+]?\d+)?$/)
          return true if value.matches?(/^\d{4}-\d{2}-\d{2}/)
          false
        end

        # Writes an `Entry` to a YAML file as a single YAML mapping
        # `{content: …, meta: …}`.
        #
        # Uses the `YAML::Nodes::Builder` API directly (rather than
        # `Hash#to_yaml`) so string scalars containing `\n` emit as
        # YAML `|` literal block scalars —Crystal's default emitter
        # emits such strings as escaped double-quoted single-line
        # values, which is unreadable for the doctype's embedded Lua
        # `script`. Every string scalar passes through
        # `emit_string_scalar`, which chooses plain / literal style.
        # Non-string leaves delegate to the default emitter.
        #
        # When `externalize` is non-nil, string scalars at a path the policy
        # names are written to a co-located sidecar file and emitted as
        # `!read_file <filename>` instead of inline. The sidecar lives next
        # to the entry YAML (same directory), so the reference stays inside
        # the `!read_file` jail on re-import.
        private def self.write_entry(path : String, entry : Entry, externalize : Externalize::Policy? = nil) : Nil
          builder = YAML::Nodes::Builder.new
          builder.mapping do
            builder.scalar("content")
            emit_any(builder, entry.content, externalize, File.dirname(path), [] of String)
            builder.scalar("meta")
            emit_any(builder, entry.meta, nil, File.dirname(path), [] of String)
          end
          File.open(path, "w") do |io|
            YAML.build(io) { |yaml| builder.document.to_yaml(yaml) }
          end
        end

        # Emits a `JSON::Any` value as a YAML node tree. Mappings emit
        # as a YAML mapping (key insertion order preserved — `JSON::Any`
        # wraps a `Hash(String, JSON::Any)` whose iteration is insertion
        # order in Crystal, so the on-disk field order matches the
        # original doctype definition).
        #
        # *externalize* is the active policy (nil = inline). *base_dir* is
        # the directory of the entry YAML — the sidecar's home. *path* is
        # the JSON key path from the content root to the current node; when
        # a string scalar's path matches the policy, it is externalized.
        private def self.emit_any(
          builder : YAML::Nodes::Builder,
          value : JSON::Any,
          externalize : Externalize::Policy?,
          base_dir : String,
          path : Array(String),
        ) : Nil
          case raw = value.raw
          when Hash(String, JSON::Any)
            builder.mapping do
              raw.each do |k, v|
                emit_any(builder, JSON::Any.new(k), nil, base_dir, path)
                emit_any(builder, v, externalize, base_dir, path + [k])
              end
            end
          when Array(JSON::Any)
            builder.sequence do
              raw.each_with_index do |v, i|
                emit_any(builder, v, externalize, base_dir, path + [i.to_s])
              end
            end
          when String
            emit_string_scalar(builder, raw, externalize, base_dir, path)
          when Bool
            builder.scalar(raw.to_s)
          when Int64
            builder.scalar(raw.to_s)
          when Float64
            builder.scalar(raw.to_s)
          when Nil
            builder.scalar("")
          else
            # Should not happen for well-formed entries — fallback to
            # the default emitter for any unexpected JSON::Any leaf type.
            builder.scalar(raw.to_s)
          end
        end

        # Emits a string scalar. When the scalar sits at a path the
        # *externalize* policy names, its contents are written to the
        # sidecar file and the scalar is emitted as `!read_file <filename>`
        # (a tagged scalar). Otherwise multi-line strings use the YAML
        # literal block style (`|`), preserving every embedded newline and
        # indentation. Single-line strings are quoted when
        # `needs_yaml_quoting?` flags them as YAML-reserved words that the
        # reader would otherwise coerce to a bool / number / null — the YAML
        # 1.1 core schema (which Crystal's reader uses) treats the bare
        # tokens `yes`, `no`, `on`, `off`, `true`, `false`, `null` as their
        # typed counterparts, so an enum value like `key: no` would
        # round-trip back as `false` and break `EnumValue.from_json`.
        #
        # The literal block style requires the value to end with a newline
        # (the YAML spec treats a `|` block as ending at the last non-empty
        # line). A trailing `\n` is appended when the string does not already
        # end with one; on read the YAML parser returns the string with the
        # trailing newline, which is semantically equal to the original for
        # the doctype's Lua script (a trailing newline is the Lua convention
        # for a final `return export`) and for any other multi-line content.
        private def self.emit_string_scalar(
          builder : YAML::Nodes::Builder,
          value : String,
          externalize : Externalize::Policy?,
          base_dir : String,
          path : Array(String),
        ) : Nil
          if (filename = externalize.try(&.filename_for(path))) && !value.empty?
            write_sidecar(base_dir, filename, value)
            builder.scalar(filename, tag: READ_FILE_TAG)
            return
          end

          if value.includes?('\n')
            literal = value.ends_with?('\n') ? value : value + '\n'
            builder.scalar(literal, style: YAML::ScalarStyle::LITERAL)
          elsif needs_yaml_quoting?(value)
            builder.scalar(value, style: YAML::ScalarStyle::DOUBLE_QUOTED)
          else
            builder.scalar(value)
          end
        end

        # Writes *value* to the sidecar file at `base_dir/filename`. The
        # parent directory is created if absent (e.g. the `hooks/` folder).
        # The file is written verbatim — no trailing newline is added, so
        # the round-trip preserves the exact script bytes.
        private def self.write_sidecar(base_dir : String, filename : String, value : String) : Nil
          target = File.join(base_dir, filename)
          parent = File.dirname(target)
          Dir.mkdir_p(parent) unless Dir.exists?(parent)
          File.write(target, value)
        end
      end
    end
  end
end
