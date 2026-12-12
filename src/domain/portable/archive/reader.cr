# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "compress/zip"
require "json"
require "yaml"
require "file"
require "file_utils"
require "../../../util/yaml_include"

module Facet
  module Domain
    module Portable
      module Archive
        # ── Readers ────────────────────────────────────────────────────────

        # Reads a bundle from `path`. Auto-detects directory, zip, and
        # tarball forms — a zip by extension or `PK` magic bytes.
        def self.read(path : String) : Bundle
          unless File.exists?(path)
            raise Error.new("Bundle path does not exist: #{path}")
          end
          if File.directory?(path)
            read_directory(path)
          elsif zip?(path)
            read_zip(path)
          else
            read_tarball(path)
          end
        end

        # Reads a bundle from a directory tree. `scratch_root` is set when
        # the tree came out of a tarball extraction — the directory
        # `DocumentSource` then removes the scratch on `close`, so the temp
        # tree lives exactly as long as the bundle. `documents_override`
        # replaces the on-disk `documents/` section entirely (the zip
        # reader's in-archive source).
        private def self.read_directory(
          path : String,
          *,
          scratch_root : String? = nil,
          documents_override : DocumentSource? = nil,
        ) : Bundle
          meta, format_version = parse_bundle_yml(File.join(path, "bundle.yml"))
          source_domain = meta["source_domain"].as_s
          exported_at = meta["exported_at"].as_s
          facet_version = meta["facet_version"].as_s

          entry_ext = entry_extension(format_version)
          domain = read_entry(File.join(path, "domain#{entry_ext}"), format_version)

          doctypes = [] of {doctype: String, entry: Entry}
          dt_dir = File.join(path, "doctypes")
          if Dir.exists?(dt_dir)
            Dir.glob(File.join(dt_dir, "*#{entry_ext}")).sort!.each do |f|
              name = File.basename(f, entry_ext)
              doctypes << {doctype: name, entry: read_entry(f, format_version)}
            end
          end

          document_views = {} of String => Array({kind: String, entry: Entry})
          collection_views = {} of String => Array(CollectionView)
          views = File.join(path, "views")
          if Dir.exists?(views)
            traverse_views(views, document_views, collection_views, format_version)
          end

          documents : DocumentSource = documents_override || begin
            documents_root = File.join(path, "documents")
            if Dir.exists?(documents_root)
              DocumentSource::Directory.new(documents_root, format_version, scratch_root)
            else
              DocumentSource::Empty.new
            end
          end

          role_templates = [] of RoleTemplateEntry
          role_templates_root = File.join(path, "role_templates")
          if Dir.exists?(role_templates_root)
            Dir.glob(File.join(role_templates_root, "*#{entry_ext}")).sort!.each do |f|
              name = File.basename(f, entry_ext)
              role_templates << RoleTemplateEntry.new(name, read_entry(f, format_version))
            end
          end

          Bundle.new(source_domain, exported_at, facet_version, domain, doctypes, document_views, collection_views, documents, role_templates)
        end

        # Reads a bundle from a `.tar.gz` by extracting it into a temp
        # directory and delegating to `read_directory`. On success the
        # scratch tree belongs to the bundle's directory `DocumentSource` —
        # `Bundle#close` removes it. On failure this method removes it
        # itself, so a refused bundle leaves nothing behind.

        private def self.read_tarball(path : String) : Bundle
          scratch = File.tempname("facet-domain-bundle-extract")
          Dir.mkdir_p(scratch)
          begin
            run_tar(["-xzf", File.expand_path(path)], scratch, "tar extract")

            root = find_bundle_root(scratch)
            read_directory(root, scratch_root: scratch)
          rescue ex
            FileUtils.rm_r(scratch) if Dir.exists?(scratch)
            raise ex
          end
        end

        # Reads a zip archive. Only the definitions land on disk: the
        # `documents/*` entries are skipped (the `!read_file` jail needs
        # real files, and documents never carry sidecars), and the document
        # rows are read straight out of the archive through the
        # `DocumentSource::Zip` random-access handle — no scratch tree of
        # document files at any row count. Definition entries are validated
        # before any byte lands on disk: a name that would escape the
        # extraction root (absolute, or carrying a `..` segment) aborts the
        # whole read — an archive arriving over HTTP is untrusted input.
        private def self.read_zip(path : String) : Bundle
          scratch = File.tempname("facet-domain-bundle-extract")
          Dir.mkdir_p(scratch)
          begin
            Compress::Zip::File.open(path) do |zip|
              zip.entries.each do |entry|
                name = safe_entry_name(entry.filename)
                next if name.starts_with?("documents/")
                target = File.join(scratch, name)
                if entry.dir?
                  Dir.mkdir_p(target)
                else
                  Dir.mkdir_p(File.dirname(target))
                  File.open(target, "wb") do |f|
                    entry.open { |io| IO.copy(io, f) }
                  end
                end
              end
            end

            root = find_bundle_root(scratch)
            # Re-parse the metadata so the documents source picks the
            # per-file entry decoder the bundle's format version calls for
            # (YAML for v2+, JSON for the legacy v1).
            _, format_version = parse_bundle_yml(File.join(root, "bundle.yml"))
            documents = DocumentSource::Zip.new(path, format_version)
            read_directory(root, documents_override: documents)
          rescue ex : Compress::Zip::Error
            raise Error.new("Unreadable zip archive: #{ex.message}")
          ensure
            FileUtils.rm_r(scratch) if Dir.exists?(scratch)
          end
        end

        # Validates one zip entry name and returns it in normalised form.
        # Raises `Error` when the name would escape the extraction root:
        # empty, an absolute path, or any `..` path segment. Backslashes
        # normalise to forward slashes first — some Windows tools write
        # separators that way.
        private def self.safe_entry_name(name : String) : String
          normalised = name.gsub('\\', '/')
          if normalised.empty? || normalised.starts_with?('/') || normalised.split('/').includes?("..")
            raise Error.new("Unsafe zip entry name: #{name.inspect}")
          end
          normalised
        end

        # Walks the `views/` tree and populates the `document_views` and
        # `collection_views` maps. `document_views` are keyed by qualified
        # doctype and enumerated by `kind`; `collection_views` are keyed by
        # qualified doctype and enumerated by slug basename.
        private def self.traverse_views(
          views_root : String,
          document_views : Hash(String, Array({kind: String, entry: Entry})),
          collection_views : Hash(String, Array(CollectionView)),
          format_version : Int32,
        ) : Nil
          entry_ext = entry_extension(format_version)
          Dir.glob(File.join(views_root, "*", "*")).each do |view_kind_dir|
            next unless Dir.exists?(view_kind_dir)
            qualified = File.basename(File.dirname(view_kind_dir))
            kind = File.basename(view_kind_dir)
            next unless kind == "document_views" || kind == "collection_views"

            files = Dir.glob(File.join(view_kind_dir, "*#{entry_ext}")).sort!
            case kind
            when "document_views"
              arr = document_views[qualified] ||= [] of {kind: String, entry: Entry}
              files.each do |f|
                name = File.basename(f, entry_ext)
                arr << {kind: name, entry: read_entry(f, format_version)}
              end
            when "collection_views"
              arr = collection_views[qualified] ||= [] of CollectionView
              files.each do |f|
                name = File.basename(f, entry_ext)
                arr << CollectionView.new(name, read_entry(f, format_version))
              end
            end
          end
        end

        # ── Entry readers ─────────────────────────────────────────────────

        # Searches `scratch` (one or two levels deep) for a `bundle.yml`
        # and returns its containing directory. Raises if none is found.
        private def self.find_bundle_root(scratch : String) : String
          direct = File.join(scratch, "bundle.yml")
          return scratch if File.exists?(direct)

          Dir.glob(File.join(scratch, "*")).each do |child|
            next unless Dir.exists?(child)
            return child if File.exists?(File.join(child, "bundle.yml"))
          end

          raise Error.new("No bundle.yml found inside tarball")
        end

        # Parses `bundle.yml`. Hand-rolled schema validation so the
        # reader does not silently accept unknown or future formats.
        # Returns the coerced field map and the validated `format_version`
        # integer so the reader can dispatch the entry-file decoder
        # (YAML for v2+, JSON for the legacy v1).
        private def self.parse_bundle_yml(path : String) : {Hash(String, YAML::Any), Int32}
          unless File.exists?(path)
            raise Error.new("Missing bundle.yml — not a portable-domain bundle")
          end
          parsed = begin
            YAML.parse(File.read(path))
          rescue ex : YAML::ParseException
            # Name the file — a bare YAML backtrace is useless to the
            # operator hand-editing a bundle (B-26).
            raise Error.new("#{path}: line #{ex.line_number}: #{ex.message}")
          end
          begin
            hash = parsed.as_h
          rescue TypeCastError
            raise Error.new("#{path}: the document must be a YAML mapping")
          end

          format_version_any = hash["format_version"]?
          unless format_version_any && (raw = format_version_any.raw) && raw.is_a?(Int64)
            raise Error.new("Unsupported bundle format_version (expected #{FORMAT_VERSION} or #{LEGACY_FORMAT_VERSION}, got #{format_version_any.try(&.raw).inspect})")
          end
          format_version = raw.as(Int64).to_i
          unless format_version == FORMAT_VERSION || format_version == LEGACY_FORMAT_VERSION
            raise Error.new("Unsupported bundle format_version (expected #{FORMAT_VERSION} or #{LEGACY_FORMAT_VERSION}, got #{format_version})")
          end

          %w[source_domain exported_at facet_version].each do |k|
            unless hash[k]?.try(&.raw).is_a?(String)
              raise Error.new("bundle.yml is missing required string field: #{k}")
            end
          end

          coerced = {} of String => YAML::Any
          hash.each do |k, v|
            # YAML::Any hash keys are themselves `YAML::Any` whose `.raw`
            # is the underlying scalar. Anything other than a String key
            # (e.g. an int or bool from a malformed YAML) is skipped.
            if k.raw.is_a?(String)
              coerced[k.as_s] = v
            end
          end
          {coerced, format_version}
        end

        # File extension used by entry files for the given bundle
        # `format_version`. v2+ uses `.yml`; the legacy v1 used `.json`.
        private def self.entry_extension(format_version : Int32) : String
          format_version >= FORMAT_VERSION ? ".yml" : ".json"
        end

        # Reads a `{content, meta}` entry file into an `Entry`. Dispatches
        # by `format_version`: YAML for v2+, JSON for v1.
        private def self.read_entry(path : String, format_version : Int32) : Entry
          if format_version >= FORMAT_VERSION
            read_entry_yaml(path)
          else
            read_entry_json(path)
          end
        end

        # Reads a YAML entry file (`content: …\nmeta: …`) into an `Entry`.
        # Crystal's `YAML.parse` returns `YAML::Any`, but the rest of the
        # portable-domain code works in `JSON::Any`. Round-tripping through
        # JSON preserves value types (Int64 → Int64, etc.) for the
        # `content_identical?` canonical comparison.
        #
        # Parsing goes through `Util::YamlInclude.parse_file`, which resolves
        # the `!read_file <relative-path>` directive against the entry file's
        # own directory. The expansion is jail-restricted to that directory
        # and its descendants (no `..` traversal, no absolute paths, no
        # symlinks pointing outside), so a fixture YAML cannot reach outside
        # its own folder. See `src/util/yaml_include.cr`.
        #
        # The IO form serves the zip `DocumentSource` — an entry read
        # straight out of the archive has no disk path, so errors carry the
        # `display_path` (`{zip}!documents/{qualified}/{file}`) instead.
        # IO-based parsing has no jail: a zip entry cannot name a sidecar
        # file, so the reader rejects the `!read_file` tag outright.
        def self.read_entry_yaml(path : String) : Entry
          parsed = begin
            Facet::Util::YamlInclude.parse_file(path, [Facet::Util::YamlTag::ReadFileTag.new])
          rescue ex : YAML::ParseException
            # `YAML::ParseException` knows line/column but not the file —
            # the reader is the only place that can name it (B-26).
            raise Error.new("#{path}: line #{ex.line_number}: #{ex.message}")
          rescue ex : Facet::Util::YamlInclude::IncludeError
            # A missing entry file (or a missing `!read_file` sidecar)
            # arrives as an `ExpandError` naming the path — re-wrap it as
            # the reader's own error type so the CLI and the import job
            # render a clean line instead of a backtrace (B-26 residual).
            raise Error.new(ex.message || "#{path}: unreadable entry")
          end
          entry_from_yaml(parsed, path)
        end

        def self.read_entry_yaml(io : IO, display_path : String) : Entry
          parsed = begin
            raw = io.gets_to_end
            Facet::Util::YamlInclude.parse_string(raw, [Facet::Util::YamlTag::ReadFileTag.new], source_file: display_path)
          rescue ex : YAML::ParseException
            raise Error.new("#{display_path}: line #{ex.line_number}: #{ex.message}")
          rescue ex : Facet::Util::YamlInclude::IncludeError
            # An entry read straight out of an archive has no file context:
            # a `!read_file` reference inside it is refused (the handler's
            # own error), same contract as on disk.
            raise Error.new(ex.message || "#{display_path}: unreadable entry")
          end
          entry_from_yaml(parsed, display_path)
        end

        # Shared shape pass behind both `read_entry_yaml` forms: a YAML
        # mapping into the `{content, meta}` entry.
        private def self.entry_from_yaml(parsed : YAML::Any, display_path : String) : Entry
          hash = parsed.as_h?
          content_any = hash && hash["content"]?
          meta_any = hash && hash["meta"]?
          content = content_any ? yaml_to_json_any(content_any) : JSON::Any.new(nil)
          meta = meta_any ? yaml_to_json_any(meta_any) : JSON::Any.new(nil)
          Entry.new(content, meta)
        end

        # Reads a v1 legacy `{"content", "meta"}` JSON entry file.
        def self.read_entry_json(path : String) : Entry
          raw = begin
            JSON.parse(File.read(path)).as_h
          rescue ex : JSON::ParseException
            raise Error.new("#{path}: line #{ex.line_number}: #{ex.message}")
          rescue File::NotFoundError
            raise Error.new("#{path}: file does not exist")
          end
          entry_from_json_hash(raw)
        end

        def self.read_entry_json(io : IO, display_path : String) : Entry
          begin
            raw = JSON.parse(io).as_h
          rescue ex : JSON::ParseException
            raise Error.new("#{display_path}: line #{ex.line_number}: #{ex.message}")
          end
          entry_from_json_hash(raw)
        end

        private def self.entry_from_json_hash(raw : Hash(String, JSON::Any)) : Entry
          content = raw["content"]? || JSON::Any.new(nil)
          meta = raw["meta"]? || JSON::Any.new(nil)
          Entry.new(content, meta)
        end

        # ── Helpers ────────────────────────────────────────────────────────

        # Runs the system `tar` binary with `args` from `chdir`. Raises
        # `Error`, labelled with `what`, when the process exits non-zero.
        private def self.run_tar(args : Array(String), chdir : String, what : String) : Nil
          stderr = IO::Memory.new
          stdout = IO::Memory.new
          status = Process.run(
            "tar",
            args,
            output: stdout,
            error: stderr,
            chdir: chdir,
          )
          unless status.success?
            raise Error.new("#{what} failed with status #{status.exit_code}: #{stderr.to_s.empty? ? "(no stderr)" : stderr.to_s}")
          end
        end

        # True when `path` ends in `.tar.gz` or `.tgz`.
        def self.tarball?(path : String) : Bool
          down = path.downcase
          down.ends_with?(".tar.gz") || down.ends_with?(".tgz")
        end

        # Zip local-file header signatures: a normal archive, an empty
        # archive (end-of-central-directory only), and a spanned archive.
        ZIP_MAGICS = ["PK\x03\x04", "PK\x05\x06", "PK\x07\x08"].map(&.to_slice)

        # True when `path` looks like a zip container: the `.zip`
        # extension, or a file whose first four bytes carry one of the
        # `PK` magic signatures. The magic check is what lets an HTTP
        # upload be identified by content when no filename rides along.
        def self.zip?(path : String) : Bool
          return true if path.downcase.ends_with?(".zip")
          return false unless File.file?(path)

          header = Bytes.new(4)
          File.open(path, "rb") do |f|
            return false unless f.read_fully?(header)
          end
          ZIP_MAGICS.includes?(header)
        end

        # Constructs a slug for a `core.CollectionView` on disk. Uses the
        # view's `id` (the projection id) when present, otherwise falls
        # back to a sanitised `name`. The slug is opaque to the import —
        # it exists only to give the file a stable, reviewable name.
        def self.collection_view_slug(id : String?, name : String?) : String
          if id && !id.empty?
            return id.gsub(/[^A-Za-z0-9_.-]/, '_')
          end
          base = (name && !name.empty?) ? name : "view"
          base.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/^_|_$/, "")
        end
      end
    end
  end
end
