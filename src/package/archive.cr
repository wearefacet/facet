# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "compress/zip"
require "json"
require "yaml"
require "file"
require "file_utils"

require "../config"
require "../util/yaml_include"
require "../util/yaml_json"
require "../domain/portable/archive"
require "./manifest"
require "./checksums"
require "./metadata"

module Facet
  module Package
    # The package archive — the `.facet-pkg` zip (or its unpacked
    # directory form) and the in-memory `Envelope` model.
    #
    # A package is an **envelope around unchanged domain bundles**
    # (plan §3): `domains/` carries `format_version: 2` bundles exactly
    # as `facet domain:export` produced them, and the envelope adds the
    # sections a bundle deliberately lacks — the manifest, role
    # templates, suggested roles, hosted apps, seed data, and the
    # checksum sheet.
    #
    # ```text
    # crm-b2b-1.2.0.facet-pkg/
    # ├── package.yml            # the manifest (see Manifest)
    # ├── domains/
    # │   └── crm.facet-domain/  # unchanged v2 domain bundle
    # ├── role_templates/        # { content, meta } — iam.RoleTemplate
    # ├── roles/                 # suggested roles: { name, label, level, template_refs }
    # ├── apps/
    # │   └── pipeline-board/
    # │       ├── app.yml        # app.App content minus instance fields
    # │       └── dist/…         # static build
    # ├── seed/                  # reference data, documents/ shape
    # ├── README.md
    # └── CHECKSUMS              # sha256 of every file (see Checksums)
    # ```
    #
    # Reading is strict: unknown section layouts, unsafe zip entry names,
    # duplicate entries, a total unpacked size past the cap, and a failing
    # `CHECKSUMS` verification all raise `Package::Error` with a message
    # that names the offending path. The
    # cross-reference checks between the manifest and the sections live
    # in `validate` — `read` accepts structurally well-formed input,
    # `validate` judges it against its own manifest.
    module Archive
      # How many times the upload cap (`packages.max_bytes`) the total
      # unpacked size of one zip may reach. 10x is generous headroom for
      # the deflate ratio a real build reaches (source, YAML, assets); a
      # zip bomb compresses orders of magnitude better and hits the cap
      # early, before its bytes reach disk. Derived, not an operator
      # knob — the upload cap stays the one configured bound.
      UNPACK_CAP_FACTOR = 10

      # One domain bundle inside the package. `name` is the directory
      # basename without the `.facet-domain` suffix — the package's
      # default target name for the domain (renamable at install).
      # `bundle` is the unchanged portable-domain bundle.
      record DomainEntry, name : String, bundle : Domain::Portable::Archive::Bundle

      # One suggested role (`roles/{name}.yml`). The content is the raw
      # `{ name, label, level, template_refs }` descriptor — it is **not**
      # an `iam.Role` document; the installer composes the role from the
      # referenced templates when the admin ticks it.
      record Role, name : String, content : JSON::Any

      # One app dist file. Archive reads use a path, so file bytes stay on
      # disk. A byte source supports callers that build an envelope directly.
      class DistContent
        getter path : String?
        @bytes : Bytes?

        def initialize(@path : String)
          @bytes = nil
        end

        def initialize(@bytes : Bytes)
          @path = nil
        end

        def open(& : IO -> T) : T forall T
          if path = @path
            ::File.open(path, "rb") { |io| yield io }
          elsif bytes = @bytes
            io = IO::Memory.new(bytes)
            begin
              yield io
            ensure
              io.close
            end
          else
            raise Error.new("App dist content has no source")
          end
        end

        def read : Bytes
          output = IO::Memory.new
          open { |io| IO.copy(io, output) }
          output.to_slice
        end
      end

      # One hosted app (`apps/{slug}/`). `content` is the `app.yml`
      # mapping (app.App content minus the instance fields the installer
      # writes); `dist` maps each relative file name to its content source.
      class App
        getter slug : String
        getter content : JSON::Any
        getter dist : Hash(String, DistContent)

        def initialize(@slug : String, @content : JSON::Any, @dist : Hash(String, DistContent))
        end

        def initialize(@slug : String, @content : JSON::Any, dist : Hash(String, String))
          @dist = {} of String => DistContent
          dist.each { |name, path| @dist[name] = DistContent.new(path) }
        end

        def initialize(@slug : String, @content : JSON::Any, dist : Hash(String, Bytes))
          @dist = {} of String => DistContent
          dist.each { |name, bytes| @dist[name] = DistContent.new(bytes) }
        end
      end

      # Lazy access to the package's seed rows. Directory sources parse one
      # YAML file at a time. Memory sources keep the in-memory construction
      # used by service specs and callers.
      abstract class SeedSource
        abstract def each_doctype(& : String ->) : Nil
        abstract def each_document(qualified : String, & : Domain::Portable::Archive::DocumentEntry ->) : Nil

        def each_row(& : String, Domain::Portable::Archive::DocumentEntry ->) : Nil
          each_doctype do |qualified|
            each_document(qualified) do |doc|
              yield qualified, doc
            end
          end
        end

        def doctypes : Array(String)
          result = [] of String
          each_doctype { |qualified| result << qualified }
          result
        end

        def keys : Array(String)
          doctypes
        end

        def size : Int32
          count = 0
          each_row { |_qualified, _doc| count += 1 }
          count
        end

        def empty? : Bool
          doctypes.empty?
        end

        def [](qualified : String) : Array(Domain::Portable::Archive::DocumentEntry)
          rows = [] of Domain::Portable::Archive::DocumentEntry
          each_document(qualified) { |doc| rows << doc }
          rows
        end

        def to_hash : Hash(String, Array(Domain::Portable::Archive::DocumentEntry))
          result = {} of String => Array(Domain::Portable::Archive::DocumentEntry)
          each_doctype do |qualified|
            result[qualified] = self[qualified]
          end
          result
        end

        class Memory < SeedSource
          def initialize(@rows : Hash(String, Array(Domain::Portable::Archive::DocumentEntry)))
          end

          def each_doctype(& : String ->) : Nil
            @rows.each_key { |qualified| yield qualified }
          end

          def each_document(qualified : String, & : Domain::Portable::Archive::DocumentEntry ->) : Nil
            (@rows[qualified]? || [] of Domain::Portable::Archive::DocumentEntry).each do |doc|
              yield doc
            end
          end

          def size : Int32
            @rows.values.sum(&.size)
          end

          def [](qualified : String) : Array(Domain::Portable::Archive::DocumentEntry)
            @rows[qualified]
          end

          def to_hash : Hash(String, Array(Domain::Portable::Archive::DocumentEntry))
            @rows
          end
        end

        class Directory < SeedSource
          def initialize(@root : String)
          end

          def each_doctype(& : String ->) : Nil
            return unless Dir.exists?(@root)
            Dir.glob(File.join(@root, "*")).sort!.each do |qualified_dir|
              next unless Dir.exists?(qualified_dir)
              yield File.basename(qualified_dir)
            end
          end

          def each_document(qualified : String, & : Domain::Portable::Archive::DocumentEntry ->) : Nil
            qualified_dir = File.join(@root, qualified)
            return unless Dir.exists?(qualified_dir)
            Dir.glob(File.join(qualified_dir, "*.yml")).sort!.each do |file|
              doc_id = File.basename(file, ".yml")
              yield Domain::Portable::Archive::DocumentEntry.new(doc_id, Archive.read_entry(file))
            end
          end

          def size : Int32
            count = 0
            each_doctype do |qualified|
              count += Dir.glob(File.join(@root, qualified, "*.yml")).size
            end
            count
          end
        end
      end

      # The model of one package. A zip read owns its extraction directory
      # until `close`; directory reads have no scratch directory to remove.
      class Envelope
        getter manifest : Manifest
        getter domains : Array(DomainEntry)
        getter role_templates : Array(Domain::Portable::Archive::RoleTemplateEntry)
        getter roles : Array(Role)
        getter apps : Array(App)
        getter seed : SeedSource
        getter readme : String?

        @closed : Bool = false

        def initialize(
          @manifest : Manifest,
          @domains : Array(DomainEntry),
          @role_templates : Array(Domain::Portable::Archive::RoleTemplateEntry),
          @roles : Array(Role),
          @apps : Array(App),
          seed : SeedSource | Hash(String, Array(Domain::Portable::Archive::DocumentEntry)),
          @readme : String?,
          @scratch_root : String? = nil,
        )
          @seed = seed.is_a?(SeedSource) ? seed : SeedSource::Memory.new(seed)
        end

        # Releases extraction files and any resources held by domain bundles.
        def close : Nil
          return if @closed
          @closed = true
          @domains.each(&.bundle.close)
          if scratch = @scratch_root
            FileUtils.rm_r(scratch) if Dir.exists?(scratch)
          end
          nil
        end
      end

      # ── Read ────────────────────────────────────────────────────────────

      # Reads a package from `path`. A directory reads in place; anything
      # else must be a zip (the `.facet-pkg` container — detected by
      # extension or `PK` magic bytes). With `verify_checksums: true`
      # (the default), the tree must carry a matching `CHECKSUMS` file.
      # The build passes `false` — it reads a source directory that has
      # no `CHECKSUMS` yet, then writes one into the staged copy.
      def self.read(path : String, verify_checksums : Bool = true) : Envelope
        unless File.exists?(path)
          raise Error.new("Package path does not exist: #{path}")
        end
        if File.directory?(path)
          read_directory(path, verify_checksums)
        elsif zip?(path)
          read_zip(path)
        else
          raise Error.new("Unsupported package container: #{path} — expected a directory or a .facet-pkg zip")
        end
      end

      # Reads a package from a directory tree.
      def self.read_directory(path : String, verify_checksums : Bool = true) : Envelope
        read_tree(path, verify_checksums, nil)
      end

      private def self.read_tree(path : String, verify_checksums : Bool, scratch_root : String?) : Envelope
        Checksums.verify(path) if verify_checksums

        manifest = Manifest.parse_file(File.join(path, "package.yml"))
        readme_path = File.join(path, "README.md")
        readme = File.file?(readme_path) ? Metadata.read_file(readme_path) : nil

        domains = read_domains(path)
        role_templates = read_role_templates(path)
        roles = read_roles(path)
        apps = read_apps(path)
        seed = read_seed(path)

        Envelope.new(manifest, domains, role_templates, roles, apps, seed, readme, scratch_root)
      end

      # Reads a `.facet-pkg` zip by extracting it into a temp directory
      # and reading the extracted tree. The end-record entry count is
      # checked before the stdlib loads the central directory. Central sizes
      # support STORED data descriptors, and directory payloads are never
      # opened. Entry names are validated before any byte lands on disk
      # (no `..`, no absolute paths) and duplicates after normalisation are
      # refused — an archive arriving over HTTP is untrusted input.
      private def self.read_zip(path : String) : Envelope
        max_entries = Config.instance.packages.max_entries
        begin
          Domain::Portable::Archive::ZipPreflight.check_entry_count(path, max_entries)
        rescue ex : Domain::Portable::Archive::Error
          raise Error.new(ex.message || "Unreadable zip archive")
        end

        scratch = File.tempname("facet-package-extract")
        Dir.mkdir_p(scratch)
        unpack_cap = UnpackCap.new(Config.instance.packages.max_bytes * UNPACK_CAP_FACTOR)
        keep_scratch = false
        begin
          seen = Set(String).new
          begin
            Compress::Zip::File.open(path) do |zip|
              entries = zip.entries
              if entries.size > max_entries
                raise Error.new("The archive's entry count exceeds the cap of #{max_entries} — refusing the archive")
              end
              entries.each do |entry|
                name = safe_entry_name(entry.filename)
                unless seen.add?(name)
                  raise Error.new("Duplicate zip entry after normalisation: #{name.inspect}")
                end
                target = File.join(scratch, name)
                if entry.dir?
                  Dir.mkdir_p(target)
                else
                  method = entry.compression_method
                  unless method.stored? || method.deflated?
                    raise Error.new("Unreadable zip archive: Unsupported compression method: #{method}")
                  end
                  Dir.mkdir_p(File.dirname(target))
                  File.open(target, "wb") do |f|
                    entry.open { |io| IO.copy(io, UnpackWriter.new(f, unpack_cap)) }
                  end
                end
              end
            end
          rescue ex : Compress::Zip::Error | Compress::Deflate::Error | IO::EOFError | ArgumentError | OverflowError
            raise Error.new("Unreadable zip archive: #{ex.message}")
          end

          root = find_package_root(scratch)
          envelope = read_tree(root, verify_checksums: true, scratch_root: scratch)
          keep_scratch = true
          envelope
        rescue ex : Compress::Zip::Error | IO::EOFError
          raise Error.new("Unreadable zip archive: #{ex.message}")
        ensure
          FileUtils.rm_r(scratch) if !keep_scratch && Dir.exists?(scratch)
        end
      end

      # The unpack cap shared by every entry of one `read_zip`
      # extraction. `total` accumulates the actual bytes written across
      # the whole archive — not the sizes the zip's central directory
      # declares, which can understate the real uncompressed total —
      # and `record` refuses the archive once the sum passes `limit`.
      private class UnpackCap
        property total : Int64 = 0

        def initialize(@limit : Int64)
        end

        def record(size : Int) : Nil
          @total += size
          if @total > @limit
            # Qualified, as in `UnpackWriter`: inside an IO subclass a
            # bare `Error` resolves to `IO::Error`, not `Package::Error`.
            raise Package::Error.new("The archive's total unpacked size exceeds the cap of #{@limit} bytes — refusing the archive")
          end
        end
      end

      # Wraps one extraction target and charges every write to the
      # shared `UnpackCap`, before the bytes land on disk.
      private class UnpackWriter < IO
        def initialize(@io : IO, @cap : UnpackCap)
        end

        def read(slice : Bytes) : Int32
          @io.read(slice)
        end

        def write(slice : Bytes) : Nil
          @cap.record(slice.size)
          @io.write(slice)
        end
      end

      # Validates one zip entry name and returns it in normalised form.
      # Raises `Error` when the name would escape the extraction root.
      private def self.safe_entry_name(name : String) : String
        normalised = name.gsub('\\', '/')
        if normalised.empty? || normalised.starts_with?('/') || normalised.split('/').includes?("..")
          raise Error.new("Unsafe zip entry name: #{name.inspect}")
        end
        normalised
      end

      # Searches the extraction root for a `package.yml` — at the root or
      # one directory deep (a zip built with a wrapping folder). Raises
      # when neither exists.
      private def self.find_package_root(scratch : String) : String
        return scratch if File.exists?(File.join(scratch, "package.yml"))

        Dir.glob(File.join(scratch, "*")).each do |child|
          return child if Dir.exists?(child) && File.exists?(File.join(child, "package.yml"))
        end

        raise Error.new("No package.yml found inside the archive")
      end

      # True when `path` looks like a zip container: the `.facet-pkg` or
      # `.zip` extension, or a file whose first bytes carry a `PK` magic
      # signature (see `Domain::Portable::Archive.zip?`).
      def self.zip?(path : String) : Bool
        down = path.downcase
        return true if down.ends_with?(".facet-pkg") || down.ends_with?(".zip")
        return false unless File.file?(path)

        header = Bytes.new(4)
        File.open(path, "rb") do |f|
          return false unless f.read_fully?(header)
        end
        Domain::Portable::Archive::ZIP_MAGICS.includes?(header)
      end

      # ── Section readers ───────────────────────────────────────────────

      # Reads every `domains/{name}.facet-domain` directory. A stray file
      # or an unsuffixed directory under `domains/` is refused — the
      # layout has one shape and the error should say so.
      private def self.read_domains(path : String) : Array(DomainEntry)
        domains_root = File.join(path, "domains")
        return [] of DomainEntry unless Dir.exists?(domains_root)

        entries = [] of DomainEntry
        Dir.children(domains_root).sort!.each do |child|
          child_path = File.join(domains_root, child)
          unless child.ends_with?(".facet-domain") && Dir.exists?(child_path)
            raise Error.new("domains/#{child}: unexpected entry — a package carries one .facet-domain directory per provided domain")
          end
          name = child.sub(/\.facet-domain\z/, "")
          begin
            bundle = Domain::Portable::Archive.read(child_path)
          rescue ex : Domain::Portable::Archive::Error
            # Re-wrap so the package surface raises one error type and
            # the message still names the offending bundle file.
            raise Error.new("domains/#{child}: #{ex.message}")
          end
          entries << DomainEntry.new(name, bundle)
        end
        entries
      end

      # Reads every `role_templates/{name}.yml` — the same `{content,
      # meta}` shape the domain bundles carry.
      private def self.read_role_templates(path : String) : Array(Domain::Portable::Archive::RoleTemplateEntry)
        root = File.join(path, "role_templates")
        return [] of Domain::Portable::Archive::RoleTemplateEntry unless Dir.exists?(root)

        Dir.glob(File.join(root, "*.yml")).sort!.map do |file|
          name = File.basename(file, ".yml")
          Domain::Portable::Archive::RoleTemplateEntry.new(name, read_entry(file))
        end
      end

      # Reads every `roles/{name}.yml` — a plain descriptor mapping.
      private def self.read_roles(path : String) : Array(Role)
        root = File.join(path, "roles")
        return [] of Role unless Dir.exists?(root)

        Dir.glob(File.join(root, "*.yml")).sort!.map do |file|
          name = File.basename(file, ".yml")
          Role.new(name, read_mapping(file))
        end
      end

      # Reads every app directory: `apps/{slug}/app.yml` plus the files
      # under `dist/`. `dist/` may be absent (the installer decides
      # whether that is acceptable for the surface it is building).
      private def self.read_apps(path : String) : Array(App)
        apps_root = File.join(path, "apps")
        return [] of App unless Dir.exists?(apps_root)

        Dir.children(apps_root).sort!.map do |slug|
          app_path = File.join(apps_root, slug)
          unless Dir.exists?(app_path)
            raise Error.new("apps/#{slug}: unexpected entry — a package carries one directory per app")
          end

          app_yml = File.join(app_path, "app.yml")
          unless File.file?(app_yml)
            raise Error.new("apps/#{slug}: app.yml is missing")
          end

          dist = {} of String => DistContent
          dist_root = File.join(app_path, "dist")
          if Dir.exists?(dist_root)
            Dir.glob(File.join(dist_root, "**", "*"), match: Checksums::GLOB_MATCH).select { |f| File.file?(f) }.sort!.each do |file|
              relative = file[dist_root.size..].lstrip('/')
              dist[relative] = DistContent.new(file)
            end
          end

          App.new(slug, read_mapping(app_yml), dist)
        end
      end

      # Builds the lazy `seed/` source. The first pass parses every row and
      # discards it, so malformed YAML keeps its read-time error. Install
      # and upgrade passes parse one row again only when they need it.
      private def self.read_seed(path : String) : SeedSource
        source = SeedSource::Directory.new(File.join(path, "seed"))
        source.each_row { |_qualified, _doc| }
        source
      end

      # ── Validation ─────────────────────────────────────────────────────

      # Cross-references the envelope against its own manifest. Returns
      # every problem found — empty means the package is consistent. The
      # build aborts on any problem; the install path runs the same list
      # before writing anything.
      def self.validate(envelope : Envelope) : Array(String)
        problems = [] of String

        validate_domain_sections(envelope, problems)
        validate_doctype_identity(envelope, problems)
        validate_role_templates(envelope, problems)
        validate_roles(envelope, problems)
        validate_apps(envelope, problems)
        validate_app_grant_targets(envelope, problems)
        validate_seeds(envelope, problems)

        problems
      end

      # The `domains/` section: it must carry exactly the provided set,
      # each bundle's own source_domain must agree with its slot — the
      # slot name is the default target name (renamable at install), and
      # a mismatch would make the rename machinery rewrite the wrong
      # identity — and no two bundles may export the same source.
      private def self.validate_domain_sections(envelope : Envelope, problems : Array(String)) : Nil
        manifest = envelope.manifest

        domain_names = envelope.domains.map(&.name)
        (manifest.provides_domains - domain_names).each do |name|
          problems << "provides.domains lists '#{name}' but domains/#{name}.facet-domain is missing"
        end
        (domain_names - manifest.provides_domains).each do |name|
          problems << "domains/#{name}.facet-domain is present but not listed in provides.domains"
        end
        envelope.domains.each do |entry|
          if entry.bundle.source_domain != entry.name
            problems << "domains/#{entry.name}.facet-domain: bundle source_domain is '#{entry.bundle.source_domain}' — it must match the slot name"
          end
        end
        duplicates(envelope.domains.map(&.bundle.source_domain)).each do |source|
          problems << "two domain bundles export the same source_domain '#{source}'"
        end
      end

      # Doctype file identity: the `{QualifiedDoctype}.yml` file name is
      # the identity the import keys the landed row on, while the
      # definition's own `domain` and `doctype` fields ride in the
      # content. A file renamed without updating the content would land
      # a row whose id and content disagree — the frontend doctype
      # catalogue (content-keyed) stops matching the id-keyed rows, and
      # the REST door cannot re-save the state.
      private def self.validate_doctype_identity(envelope : Envelope, problems : Array(String)) : Nil
        envelope.domains.each do |entry|
          entry.bundle.doctypes.each do |dt|
            content = dt[:entry].content.as_h?
            declared_domain = content.try(&.["domain"]?).try(&.as_s?)
            declared_doctype = content.try(&.["doctype"]?).try(&.as_s?)
            path = "domains/#{entry.name}.facet-domain/doctypes/#{dt[:doctype]}"
            if declared_domain.nil? || declared_doctype.nil? || declared_domain.empty? || declared_doctype.empty?
              problems << "#{path}: the definition must declare its domain and doctype"
              next
            end
            if declared_domain != entry.name
              problems << "#{path}: the definition declares domain '#{declared_domain}' — it must match the bundle's domain"
            end
            if "#{declared_domain}.#{declared_doctype}" != dt[:doctype]
              problems << "#{path}: the definition declares doctype '#{declared_domain}.#{declared_doctype}' — the file name and the definition's domain and doctype fields must agree"
            end
          end
        end
      end

      # The `role_templates/` section: exact set match against provides.
      private def self.validate_role_templates(envelope : Envelope, problems : Array(String)) : Nil
        template_names = envelope.role_templates.map(&.name)
        (envelope.manifest.provides_role_templates - template_names).each do |name|
          problems << "provides.role_templates lists '#{name}' but role_templates/#{name}.yml is missing"
        end
        (template_names - envelope.manifest.provides_role_templates).each do |name|
          problems << "role_templates/#{name}.yml is present but not listed in provides.role_templates"
        end
      end

      # Suggested roles: shape and template references.
      private def self.validate_roles(envelope : Envelope, problems : Array(String)) : Nil
        manifest = envelope.manifest

        envelope.roles.each do |role|
          content = role.content.as_h?
          unless content
            problems << "roles/#{role.name}.yml must be a mapping"
            next
          end
          label = content["label"]?.try(&.as_s?)
          if label.nil? || label.empty?
            problems << "roles/#{role.name}.yml: label must be a non-empty string"
          end
          unless content["level"]?.try(&.as_i?)
            problems << "roles/#{role.name}.yml: level must be an integer"
          end
          refs = content["template_refs"]?.try(&.as_a?)
          if refs.nil?
            problems << "roles/#{role.name}.yml: template_refs must be a list of template names"
          else
            unknown_refs = refs.reject(&.as_s?).map { |value| "non-string entry #{value.raw.inspect}" }
            known_refs = refs.compact_map(&.as_s?)
            unknown_refs.each do |raw|
              problems << "roles/#{role.name}.yml: template_refs carries a #{raw}"
            end
            (known_refs - manifest.provides_role_templates).each do |ref|
              problems << "roles/#{role.name}.yml: template_refs references '#{ref}', which the package does not provide"
            end
          end
        end
      end

      # Apps: exact set match, a mapping app.yml, and a non-empty dist.
      private def self.validate_apps(envelope : Envelope, problems : Array(String)) : Nil
        manifest = envelope.manifest

        app_slugs = envelope.apps.map(&.slug)
        (manifest.provides_apps - app_slugs).each do |slug|
          problems << "provides.apps lists '#{slug}' but apps/#{slug}/ is missing"
        end
        (app_slugs - manifest.provides_apps).each do |slug|
          problems << "apps/#{slug}/ is present but not listed in provides.apps"
        end
        envelope.apps.each do |app|
          unless app.content.as_h?
            problems << "apps/#{app.slug}/app.yml must be a mapping"
          end
          if app.dist.empty?
            problems << "apps/#{app.slug}/dist: a packaged app ships its static build — dist/ is missing or empty"
          end
        end
      end

      # App grants must name doctypes the package ships or a domain it
      # requires. A grant to an undeclared doctype of a provided domain
      # lands as a ceiling on a doctype that does not exist — the app's
      # grants tab shows nothing granted while the consent summary still
      # names the phantom target. A grant to a required domain cannot be
      # resolved here (the domain lives on the installing instance); the
      # write-time authoring gate still validates the grant's shape and
      # action vocabulary at install.
      private def self.validate_app_grant_targets(envelope : Envelope, problems : Array(String)) : Nil
        manifest = envelope.manifest

        envelope.apps.each do |app|
          grants = app.content.as_h?.try(&.["grants"]?).try(&.as_a?) || next
          grants.each do |grant|
            target = grant.as_h?.try(&.["target"]?).try(&.as_s?) || next
            segment, dot, _rest = target.partition('.')
            next if dot.empty? # bare form — the grant parse refuses it with its own error

            slot = envelope.domains.find { |entry| entry.name == segment }
            if slot
              next if slot.bundle.doctypes.any? { |d| d[:doctype] == target }
              problems << "apps/#{app.slug}/app.yml: grants target '#{target}', but the '#{segment}' bundle does not declare this doctype"
            elsif !manifest.requires_domains.includes?(segment)
              problems << "apps/#{app.slug}/app.yml: grants target '#{target}', which the package does not provide or require"
            end
          end
        end
      end

      # Seed rows may only land in domains the package provides — a
      # cross-domain seed would write into an unrelated domain at
      # install time — and only into doctypes the package ships: a row
      # for an undeclared doctype would land raw, under a doctype no
      # definition describes.
      private def self.validate_seeds(envelope : Envelope, problems : Array(String)) : Nil
        envelope.seed.each_doctype do |qualified|
          problems.concat(seed_problems(envelope, envelope.manifest, qualified))
        end
      end

      # The cross-reference problems of one seed directory key — the
      # qualified doctype must name a provided domain whose bundle
      # declares the doctype.
      private def self.seed_problems(envelope : Envelope, manifest : Manifest, qualified : String) : Array(String)
        domain_segment = qualified.split(".").first?
        if domain_segment.nil? || domain_segment.empty?
          return ["seed/#{qualified}: the directory name must be a qualified doctype (domain.Doctype)"]
        end
        unless manifest.provides_domains.includes?(domain_segment)
          return ["seed/#{qualified}: seeds domain '#{domain_segment}', which the package does not provide"]
        end

        slot = envelope.domains.find { |entry| entry.name == domain_segment }
        if slot && !slot.bundle.doctypes.any? { |d| d[:doctype] == qualified }
          return ["seed/#{qualified}: the '#{domain_segment}' bundle does not declare this doctype"]
        end
        [] of String
      end

      # Values that appear more than once, in first-seen order.
      private def self.duplicates(values : Array(String)) : Array(String)
        counts = Hash(String, Int32).new(0)
        values.each { |value| counts[value] += 1 }
        values.uniq.select { |value| counts[value] > 1 }
      end

      # ── Build helpers ──────────────────────────────────────────────────

      # Copies the package layout from the author's `source` directory
      # into a fresh `target` directory — exactly the whitelisted paths,
      # never the stray files an authoring folder accumulates. Returns
      # the source paths outside the layout (not copied), so the build
      # can tell the author what the package does not carry.
      def self.stage(source : String, target : String) : Array(String)
        Dir.mkdir_p(target)
        ignored = [] of String

        copy_file(File.join(source, "package.yml"), File.join(target, "package.yml"))
        copy_file(File.join(source, "README.md"), File.join(target, "README.md"))

        copy_section_dirs(source, target, "domains", "*.facet-domain", ignored)
        copy_section_files(source, target, "role_templates", ignored)
        copy_section_files(source, target, "roles", ignored)

        apps_root = File.join(source, "apps")
        if Dir.exists?(apps_root)
          Dir.children(apps_root).sort!.each do |slug|
            app_source = File.join(apps_root, slug)
            next unless Dir.exists?(app_source)
            app_target = File.join(target, "apps", slug)
            Dir.mkdir_p(app_target)
            copy_file(File.join(app_source, "app.yml"), File.join(app_target, "app.yml"))
            dist_source = File.join(app_source, "dist")
            if Dir.exists?(dist_source)
              dist_target = File.join(app_target, "dist")
              FileUtils.cp_r(dist_source, dist_target)
            end
          end
        end

        seed_root = File.join(source, "seed")
        if Dir.exists?(seed_root)
          Dir.children(seed_root).sort!.each do |qualified|
            row_source = File.join(seed_root, qualified)
            next unless Dir.exists?(row_source)
            Dir.mkdir_p(File.join(target, "seed"))
            FileUtils.cp_r(row_source, File.join(target, "seed", qualified))
          end
        end

        # Anything else in the source tree that the layout does not name.
        known_roots = %w[package.yml README.md domains role_templates roles apps seed]
        Dir.children(source).sort!.each do |child|
          ignored << child unless known_roots.includes?(child)
        end
        ignored
      end

      # Zips every file under `root` into `path` (a `.facet-pkg`), with
      # entries sorted so builds are reproducible.
      def self.write_zip(root : String, path : String) : String
        parent = File.dirname(File.expand_path(path))
        Dir.mkdir_p(parent)

        Compress::Zip::Writer.open(path) do |zip|
          tree_files(root).each do |file|
            relative = file[(root.size + 1)..]
            zip.add(relative, File.open(file))
          end
        end
        File.expand_path(path)
      end

      private def self.tree_files(root : String) : Array(String)
        Dir.glob(File.join(root, "**", "*"), match: Checksums::GLOB_MATCH).select { |p| File.file?(p) }.sort!
      end

      private def self.copy_file(from : String, to : String) : Nil
        return unless File.file?(from)
        Dir.mkdir_p(File.dirname(to))
        FileUtils.cp(from, to)
      end

      private def self.copy_section_dirs(source : String, target : String, section : String, pattern : String, ignored : Array(String)) : Nil
        section_root = File.join(source, section)
        return unless Dir.exists?(section_root)
        Dir.glob(File.join(section_root, pattern)).sort!.each do |path|
          next unless Dir.exists?(path)
          Dir.mkdir_p(File.join(target, section))
          FileUtils.cp_r(path, File.join(target, section, File.basename(path)))
        end
      end

      private def self.copy_section_files(source : String, target : String, section : String, ignored : Array(String)) : Nil
        section_root = File.join(source, section)
        return unless Dir.exists?(section_root)
        Dir.glob(File.join(section_root, "*.yml")).sort!.each do |path|
          next unless File.file?(path)
          Dir.mkdir_p(File.join(target, section))
          FileUtils.cp(path, File.join(target, section, File.basename(path)))
        end
      end

      # ── Entry readers ──────────────────────────────────────────────────

      # Reads a `{content, meta}` YAML entry — the same call shape the
      # portable reader uses, including `!read_file` sidecar expansion
      # jailed to the entry's own directory.
      def self.read_entry(path : String) : Domain::Portable::Archive::Entry
        parsed = parse_yml(path)
        hash = parsed.as_h?
        content_any = hash && hash["content"]?
        meta_any = hash && hash["meta"]?
        content = content_any ? Util::YamlJson.to_json_any(content_any) : JSON::Any.new(nil)
        meta = meta_any ? Util::YamlJson.to_json_any(meta_any) : JSON::Any.new(nil)
        Domain::Portable::Archive::Entry.new(content, meta)
      end

      # Reads a plain YAML mapping (role descriptors, app.yml).
      private def self.read_mapping(path : String) : JSON::Any
        parsed = parse_yml(path)
        unless parsed.as_h?
          raise Error.new("#{path}: expected a YAML mapping")
        end
        Util::YamlJson.to_json_any(parsed)
      end

      private def self.parse_yml(path : String) : YAML::Any
        begin
          Util::YamlInclude.parse_string(
            Metadata.read_file(path),
            [Metadata::ReadFileTag.new],
            source_file: path
          )
        rescue ex : YAML::ParseException
          raise Error.new("#{path}: line #{ex.line_number}: #{ex.message}")
        rescue ex : Util::YamlInclude::IncludeError
          raise Error.new(ex.message || "#{path}: unreadable YAML file")
        end
      end
    end
  end
end
