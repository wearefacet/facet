# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"

require "../cli/parse"
require "../database"
require "../event"
require "../index"
require "../rbac"

require "./archive"
require "./checksums"
require "./install"
require "./signature"
require "./upgrade"
require "./uninstall"
require "../domain/portable/service_error_format"

module Facet
  module Package
    # CLI for the package authoring and install loop.
    #
    # - `facet package:build <dir> [--output PATH]` — validates a package
    #   source directory (manifest, sections, cross-references, every
    #   domain bundle through the portable reader), assembles the clean
    #   package tree, writes `CHECKSUMS`, and produces the
    #   `{name}-{version}.facet-pkg` zip.
    #
    # - `facet package:install <path> [--into a=b,...] [--roles x,y]
    #   [--allow-unsigned]` — verifies and installs a package archive (or
    #   directory) into the database `DATABASE_URL` points at. The plan
    #   screen prints first; the install then runs in one transaction.
    #   The detached-signature check applies by default (`<path>.sig`
    #   beside the archive, verified against the trusted keys);
    #   `--allow-unsigned` skips it — dev and private packages only.
    #
    # - `facet package:sign <archive> --key <pem-path>` — writes the
    #   detached Ed25519 signature beside the archive (`<archive>.sig`).
    #
    # - `facet package:upgrade <path> [--allow-unsigned]
    #   [--allow-partial]` — the version-bump loop: same signature rule,
    #   plan screen with drift and removed doctypes, then the
    #   one-transaction upgrade. `--allow-partial` skips drifted surfaces
    #   instead of refusing.
    #
    # - `facet package:uninstall <name>` — prints the teardown plan, then
    #   drops the domains, detaches and deletes the templates, disables
    #   the apps, and marks the record.
    #
    # The build command never writes into the source directory: the
    # staged tree is a temp copy, so the authoring folder stays pristine.
    # The build validates structure and consistency only — the plan's
    # test-instance gate (§4.8 in `doc/plans/marketplace-v1.md`) is
    # deferred.
    module CLI
      # Parsed `package:build` arguments.
      record BuildOptions,
        source : String,
        output : String?

      # Parsed `package:install` arguments.
      record InstallOptions,
        path : String,
        into : Hash(String, String),
        roles : Array(String),
        allow_unsigned : Bool

      # Parsed `package:sign` arguments.
      record SignOptions,
        archive : String,
        key : String

      # Parsed `package:upgrade` arguments.
      record UpgradeOptions,
        path : String,
        allow_unsigned : Bool,
        allow_partial : Bool

      # `facet package:build <dir> [--output PATH]`.
      #
      # `--output` is the file path of the produced archive. The default
      # is `./{name}-{version}.facet-pkg` in the working directory.
      def self.run_build(args : Array(String)) : Int32
        options = parse_build_args(args)
        source = options.source

        unless Dir.exists?(source)
          abort "Error: package source directory does not exist: #{source}"
        end

        # 1. Manifest. Its parse errors are the first gate — everything
        #    else keys off the manifest's provides list.
        manifest = begin
          Manifest.parse_file(File.join(source, "package.yml"))
        rescue ex : Error
          abort "Error: #{ex.message}"
        end

        # 2. Structural read of every section (no CHECKSUMS yet — the
        #    build writes one into the staged tree).
        envelope = begin
          Archive.read_directory(source, verify_checksums: false)
        rescue ex : Error
          abort "Error: #{ex.message}"
        end

        begin
          # 3. Cross-references: the sections must agree with the manifest.
          problems = Archive.validate(envelope)
          unless problems.empty?
            abort "Error: package is inconsistent (#{problems.size} problem#{problems.size == 1 ? "" : "s"}):\n  " + problems.join("\n  ")
          end

          # 4. Stage the clean tree, checksum it, zip it.
          output = options.output || manifest.file_name
          output = File.expand_path(output)
          scratch = File.tempname("facet-package-build")
          Dir.mkdir_p(scratch)
          begin
            ignored = Archive.stage(source, scratch)
            Checksums.write(scratch)
            written = Archive.write_zip(scratch, output)
          ensure
            FileUtils.rm_r(scratch) if Dir.exists?(scratch)
          end

          print_build_summary(manifest, envelope, ignored, written)
          0
        ensure
          envelope.close
        end
      end

      # `facet package:install <path> [--into provided=target,...] [--roles name,...]`.
      #
      # Reads the package (a `.facet-pkg` zip or its unpacked directory;
      # `CHECKSUMS` verified), prints the plan, and installs in one
      # transaction. The CLI run has no event subscribers, so the manager
      # is an `InProcessManager` — the post-commit flush drops the
      # enqueued events instead of requiring Redis. Index DDL runs
      # synchronously inside the install transaction, the same position
      # `Migrate.seed_core` pins it in.
      def self.run_install(args : Array(String)) : Int32
        options = parse_install_args(args)
        verify_cli_signature(options.path, options.allow_unsigned)

        envelope = begin
          Archive.read(options.path)
        rescue ex : Error
          abort "Error reading '#{options.path}': #{ex.message}"
        end

        begin
          Facet::Event::Publisher.manager = Event::InProcessManager.new
          Facet::Index::Manager.synchronous = true
          Facet::Database.init
          Facet::Database.with_db do |db|
            plan = Install.plan(db, envelope, into: options.into, roles: options.roles)
            if plan.is_a?(Facet::ServiceError)
              abort Domain::Portable::ServiceErrorFormat.format("Error planning '#{options.path}'", plan)
            end
            print_install_plan(plan)

            result = begin
              Install.call(db, envelope, into: options.into, roles: options.roles)
            rescue ex : PQ::PQError
              abort install_db_error(options.path, ex)
            end
            case result
            in Install::Result
              print_install_summary(result)
            in Facet::ServiceError
              abort Domain::Portable::ServiceErrorFormat.format("Error installing '#{options.path}'", result)
            end
            Facet::Event::Publisher.flush
          end
          drain_index_ddl_and_close
          0
        ensure
          envelope.close
        end
      end

      # Parses `package:install` arguments. `--into` accepts a
      # comma-separated `provided=target` list; `--roles` a
      # comma-separated list of suggested-role names to create.
      private def self.parse_install_args(args : Array(String)) : InstallOptions
        into_raw : String? = nil
        roles_raw : String? = nil
        allow_unsigned = false

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: facet package:install <path> [--into provided=target,...] [--roles name,...] [--allow-unsigned]"
          opts.on("--into MAP", "Rename provided domains: comma-separated provided=target pairs (e.g. crm=crm2)") do |value|
            into_raw = value
          end
          opts.on("--roles NAMES", "Create these suggested roles: comma-separated role names") do |value|
            roles_raw = value
          end
          opts.on("--allow-unsigned", "Skip the detached-signature check (dev and private packages)") do
            allow_unsigned = true
          end
          opts.on("-h", "--help", "Show this help") do
            puts opts
            exit 0
          end
          opts.invalid_option do |flag|
            abort "Error: unknown option for package:install: #{flag}"
          end
        end
        parser.parse(args)

        positional = args.reject(&.starts_with?("--"))
        if positional.empty?
          abort "Usage: facet package:install <path> [--into provided=target,...] [--roles name,...] [--allow-unsigned]\nError: a package path is required"
        end
        if positional.size > 1
          abort "Error: package:install takes one package path (got: #{positional.join(", ")})"
        end

        into = {} of String => String
        if into_value = into_raw
          into_value.split(',').each do |pair|
            next if pair.strip.empty?
            provided, _, target = pair.partition('=')
            provided = provided.strip
            target = target.strip
            abort "Error: --into entries must be provided=target pairs (got: '#{pair}')" if provided.empty? || target.empty?
            into[provided] = target
          end
        end

        if roles_value = roles_raw
          roles = roles_value.split(',').map(&.strip).reject(&.empty?)
        else
          roles = [] of String
        end
        InstallOptions.new(positional.first, into, roles, allow_unsigned)
      end

      # The CLI-side signature gate (plan §4.5): the detached-signature
      # check applies by default — a `<path>.sig` file must sit beside the
      # archive and verify against the trusted keys. `--allow-unsigned`
      # skips it; a directory package cannot carry a detached signature,
      # so it always needs the flag.
      private def self.verify_cli_signature(path : String, allow_unsigned : Bool) : Nil
        return if allow_unsigned

        sig_path = "#{path}.sig"
        unless File.file?(sig_path)
          abort "Error: no signature file at '#{sig_path}' — sign with `facet package:sign`, or pass --allow-unsigned"
        end

        signature = File.read(sig_path).strip
        unless Signature.verify?(path, signature)
          abort "Error: package signature does not verify against any trusted key (#{sig_path})"
        end
      end

      # `facet package:sign <archive> --key <pem-path>`.
      #
      # Writes the detached Ed25519 signature beside the archive —
      # `<archive>.sig`, one line of standard base64 over the archive's
      # exact bytes. The key file holds an Ed25519 private key PEM
      # (`openssl genpkey -algorithm ed25519`).
      def self.run_sign(args : Array(String)) : Int32
        options = parse_sign_args(args)
        archive = options.archive

        unless File.file?(archive)
          abort "Error: package archive does not exist: #{archive}"
        end
        unless File.file?(options.key)
          abort "Error: signing key file does not exist: #{options.key}"
        end

        signature = begin
          Signature.sign(archive, File.read(options.key))
        rescue ex : Signature::Error
          abort "Error signing '#{archive}': #{ex.message}"
        end

        sig_path = "#{archive}.sig"
        File.write(sig_path, "#{signature}\n")
        puts "Signed #{archive}"
        puts "  signature: #{sig_path}"
        0
      end

      # Parses `package:sign` arguments. `--key` is required — the
      # Ed25519 private key PEM file.
      private def self.parse_sign_args(args : Array(String)) : SignOptions
        key : String? = nil

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: facet package:sign <archive> --key <pem-path>"
          opts.on("--key PATH", "Ed25519 private key PEM file (openssl genpkey -algorithm ed25519)") do |value|
            key = value
          end
          opts.on("-h", "--help", "Show this help") do
            puts opts
            exit 0
          end
          opts.invalid_option do |flag|
            abort "Error: unknown option for package:sign: #{flag}"
          end
        end
        parser.parse(args)

        positional = args.reject(&.starts_with?("--"))
        if positional.empty?
          abort "Usage: facet package:sign <archive> --key <pem-path>\nError: a package archive is required"
        end
        if positional.size > 1
          abort "Error: package:sign takes one archive path (got: #{positional.join(", ")})"
        end
        # `key` is closure-assigned (the OptionParser block), so type
        # narrowing needs a fresh local.
        key_value = key
        if key_value.nil?
          abort "Usage: facet package:sign <archive> --key <pem-path>\nError: --key is required"
        end

        SignOptions.new(positional.first, key_value)
      end

      # `facet package:upgrade <path> [--allow-unsigned] [--allow-partial]`.
      #
      # The version-bump loop for an already-installed package: verify,
      # print the upgrade plan (drift and removed doctypes included),
      # then run the one-transaction upgrade. `--allow-partial` skips
      # drifted surfaces instead of refusing; the record then lands
      # `partially_upgraded`.
      def self.run_upgrade(args : Array(String)) : Int32
        options = parse_upgrade_args(args)
        verify_cli_signature(options.path, options.allow_unsigned)

        envelope = begin
          Archive.read(options.path)
        rescue ex : Error
          abort "Error reading '#{options.path}': #{ex.message}"
        end

        begin
          Facet::Event::Publisher.manager = Event::InProcessManager.new
          Facet::Index::Manager.synchronous = true
          Facet::Database.init
          Facet::Database.with_db do |db|
            plan = Upgrade.plan(db, envelope)
            if plan.is_a?(Facet::ServiceError)
              abort Domain::Portable::ServiceErrorFormat.format("Error planning upgrade '#{options.path}'", plan)
            end
            print_upgrade_plan(plan)

            result = Upgrade.call(db, envelope, allow_partial: options.allow_partial)
            case result
            in Upgrade::Result
              print_upgrade_summary(result)
            in Facet::ServiceError
              abort Domain::Portable::ServiceErrorFormat.format("Error upgrading '#{options.path}'", result)
            end
            Facet::Event::Publisher.flush
          end
          drain_index_ddl_and_close
          0
        ensure
          envelope.close
        end
      end

      # Parses `package:upgrade` arguments.
      private def self.parse_upgrade_args(args : Array(String)) : UpgradeOptions
        allow_unsigned = false
        allow_partial = false

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: facet package:upgrade <path> [--allow-unsigned] [--allow-partial]"
          opts.on("--allow-unsigned", "Skip the detached-signature check (dev and private packages)") do
            allow_unsigned = true
          end
          opts.on("--allow-partial", "Skip drifted surfaces instead of refusing; the record lands 'partially_upgraded'") do
            allow_partial = true
          end
          opts.on("-h", "--help", "Show this help") do
            puts opts
            exit 0
          end
          opts.invalid_option do |flag|
            abort "Error: unknown option for package:upgrade: #{flag}"
          end
        end
        parser.parse(args)

        positional = args.reject(&.starts_with?("--"))
        if positional.empty?
          abort "Usage: facet package:upgrade <path> [--allow-unsigned] [--allow-partial]\nError: a package path is required"
        end
        if positional.size > 1
          abort "Error: package:upgrade takes one package path (got: #{positional.join(", ")})"
        end

        UpgradeOptions.new(positional.first, allow_unsigned, allow_partial)
      end

      # The upgrade review screen — versions, surfaces, and the drift
      # list the admin must decide about before anything is written.
      private def self.print_upgrade_plan(plan : Upgrade::Plan) : Nil
        puts "Upgrading package: #{plan.installed_version} -> #{plan.target_version}"
        plan.domains.each do |pair|
          arrow = pair[:target] == pair[:provided] ? "" : "  (renamed)"
          puts "  domain:   #{pair[:provided]} -> #{pair[:target]}#{arrow}"
        end
        puts "  doctypes: #{plan.doctypes.size}" unless plan.doctypes.empty?
        puts "  templates: #{plan.role_templates.join(", ")}" unless plan.role_templates.empty?
        puts "  apps:     #{plan.apps.map(&.slug).join(", ")}" unless plan.apps.empty?
        puts "  seed rows: #{plan.seed_documents}" unless plan.seed_documents.zero?
        puts "  template changes: #{plan.template_impact.size}" unless plan.template_impact.empty?
        unless plan.removed_doctypes.empty?
          puts "  removed from the package (staying live): #{plan.removed_doctypes.join(", ")}"
        end
        unless plan.drift.empty?
          puts "  drift:    #{plan.drift.size} customized surface(s) — the upgrade refuses without --allow-partial:"
          plan.drift.each do |drift|
            puts "    - #{drift.kind} #{drift.id} (#{drift.state})"
          end
        end
      end

      # One screen: what the upgrade changed and the status it landed.
      private def self.print_upgrade_summary(result : Upgrade::Result) : Nil
        puts "  doctypes:  #{result.doctypes_created} created, #{result.doctypes_updated} updated, #{result.doctypes_unchanged} unchanged"
        templates = result.role_templates_created + result.role_templates_updated + result.role_templates_unchanged
        puts "  role templates: #{templates} (#{result.role_templates_created} created, #{result.role_templates_updated} updated, #{result.role_templates_unchanged} unchanged)" unless templates.zero?
        puts "  apps:     #{result.apps_updated} updated, #{result.deployments_created} deployed" unless result.apps_updated.zero? && result.deployments_created.zero?
        puts "  seed rows: #{result.seed_documents_created}" unless result.seed_documents_created.zero?
        puts "  domain documents reconciled: #{result.domain_documents_updated}" unless result.domain_documents_updated.zero?
        puts "  skipped surfaces: #{result.skipped_surfaces}" unless result.skipped_surfaces.zero?
        result.warnings.each { |warning| puts "  warning: #{warning}" }
        puts "  status:   #{result.status} (#{result.surfaces} surfaces fingerprinted)"
      end

      # `facet package:uninstall <name>`.
      #
      # Prints what the teardown removes, then drops the domains,
      # detaches and deletes the templates, disables the apps, and marks
      # the record `uninstalled` — in one transaction.
      def self.run_uninstall(args : Array(String)) : Int32
        name = parse_uninstall_args(args)

        Facet::Event::Publisher.manager = Event::InProcessManager.new
        Facet::Index::Manager.synchronous = true
        Facet::Database.init
        Facet::Database.with_db do |db|
          plan = Uninstall.plan(db, name)
          if plan.is_a?(Facet::ServiceError)
            abort Domain::Portable::ServiceErrorFormat.format("Error planning uninstall '#{name}'", plan)
          end
          print_uninstall_plan(plan)

          result = Uninstall.call(db, name)
          case result
          in Uninstall::Result
            print_uninstall_summary(result)
          in Facet::ServiceError
            abort Domain::Portable::ServiceErrorFormat.format("Error uninstalling '#{name}'", result)
          end
          Facet::Event::Publisher.flush
        end
        drain_index_ddl_and_close
        0
      end

      # Parses `package:uninstall` arguments — one positional package
      # name, no options.
      private def self.parse_uninstall_args(args : Array(String)) : String
        parser = OptionParser.new do |opts|
          opts.banner = "Usage: facet package:uninstall <name>"
          opts.on("-h", "--help", "Show this help") do
            puts opts
            exit 0
          end
          opts.invalid_option do |flag|
            abort "Error: unknown option for package:uninstall: #{flag}"
          end
        end
        parser.parse(args)

        positional = args.reject(&.starts_with?("--"))
        if positional.empty?
          abort "Usage: facet package:uninstall <name>\nError: a package name is required"
        end
        if positional.size > 1
          abort "Error: package:uninstall takes one package name (got: #{positional.join(", ")})"
        end
        positional.first
      end

      # The uninstall review screen — what the teardown removes.
      private def self.print_uninstall_plan(plan : Uninstall::Plan) : Nil
        puts "Uninstalling package: #{plan.name}"
        puts "  domains dropped:   #{plan.domains.join(", ")}" unless plan.domains.empty?
        puts "  templates deleted: #{plan.role_templates.join(", ")}" unless plan.role_templates.empty?
        puts "  apps disabled:     #{plan.apps.join(", ")}" unless plan.apps.empty?
      end

      # One screen: what the teardown removed, plus the tolerated
      # already-gone warnings.
      private def self.print_uninstall_summary(result : Uninstall::Result) : Nil
        puts "  domains dropped:   #{result.domains_dropped}"
        puts "  roles detached:    #{result.roles_detached}" unless result.roles_detached.zero?
        puts "  templates deleted: #{result.role_templates_deleted}" unless result.role_templates_deleted.zero?
        puts "  apps disabled:     #{result.apps_disabled}" unless result.apps_disabled.zero?
        result.warnings.each { |warning| puts "  warning: #{warning}" }
      end

      # The review screen — what the package will land and under which
      # names, before anything is written.
      private def self.print_install_plan(plan : Install::Plan) : Nil
        puts "Installing package:"
        plan.domains.each do |pair|
          arrow = pair[:target] == pair[:provided] ? "" : "  (renamed)"
          puts "  domain:   #{pair[:provided]} -> #{pair[:target]}#{arrow}"
        end
        puts "  doctypes: #{plan.doctypes.size}" unless plan.doctypes.empty?
        puts "  templates: #{plan.role_templates.join(", ")}" unless plan.role_templates.empty?
        puts "  roles:    #{plan.roles.join(", ")}" unless plan.roles.empty?
        puts "  apps:     #{plan.apps.map(&.slug).join(", ")}" unless plan.apps.empty?
        puts "  seed rows: #{plan.seed_documents}" unless plan.seed_documents.zero?
      end

      # One screen: what landed where, and the surface count the
      # InstalledPackage record carries.
      private def self.print_install_summary(result : Install::Result) : Nil
        result.domains.each do |pair|
          verb = pair[:created] ? "Created" : "Merged"
          puts "[#{pair[:provided]}] #{verb} domain '#{pair[:target]}'"
        end
        templates = result.role_templates_created + result.role_templates_updated + result.role_templates_unchanged
        puts "  role templates: #{templates} (#{result.role_templates_created} created, #{result.role_templates_updated} updated, #{result.role_templates_unchanged} unchanged)" unless templates.zero?
        puts "  roles:    #{result.roles_created} created" unless result.roles_created.zero?
        puts "  apps:     #{result.apps_created} registered, #{result.deployments_created} deployed" unless result.apps_created.zero?
        puts "  seed rows: #{result.seed_documents_created}" unless result.seed_documents_created.zero?
        puts "  surfaces:  #{result.surfaces} fingerprinted"
      end

      # Formats a database failure from `Install.call` for the operator —
      # the same shape `Portable::CLI.import_db_error` prints.
      private def self.install_db_error(path : String, ex : PQ::PQError) : String
        prefix = "Error installing '#{path}'"
        if Util::PgError.sqlstate(ex) == "23505"
          message = "#{prefix}: a value conflicts with a uniqueness rule"
          if constraint = Util::PgError.constraint_name(ex)
            message += " (constraint #{constraint})"
          end
          if detail = Util::PgError.detail(ex)
            message += " — #{detail}"
          end
          message
        else
          "#{prefix}: database error: #{ex.message}"
        end
      end

      # Drains `Index::Manager` background DDL fibers before closing the
      # singleton pool. Mirrors `Facet::CLI#drain_index_ddl_and_close` in
      # `src/main.cr` so a CLI run does not hang on a checked-out
      # connection holding a background fiber.
      private def self.drain_index_ddl_and_close : Nil
        unless Facet::Index::Manager.wait_for_pending_fibers
          Log.for("facet.package.cli").warn do
            "Background index fibers did not drain within the timeout — " \
            "some indexes may be left in 'pending' status; run `facet index:retry` to finish them."
          end
        end
        Facet::Database.close
      end

      # Parses `package:build` arguments. Aborts with a usage message on
      # bad input.
      private def self.parse_build_args(args : Array(String)) : BuildOptions
        output : String? = nil

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: facet package:build <dir> [--output PATH]"
          opts.on("--output PATH", "Write the .facet-pkg to PATH (default ./<name>-<version>.facet-pkg)") do |value|
            output = value
          end
          opts.on("-h", "--help", "Show this help") do
            puts opts
            exit 0
          end
          opts.invalid_option do |flag|
            abort "Error: unknown option for package:build: #{flag}"
          end
        end
        parser.parse(args)

        positional = args.reject(&.starts_with?("--"))
        if positional.empty?
          abort "Usage: facet package:build <dir> [--output PATH]\nError: a package source directory is required"
        end
        if positional.size > 1
          abort "Error: package:build takes one source directory (got: #{positional.join(", ")})"
        end

        BuildOptions.new(positional.first, output)
      end

      # One screen: what the package carries and where the archive went.
      private def self.print_build_summary(
        manifest : Manifest,
        envelope : Archive::Envelope,
        ignored : Array(String),
        written : String,
      ) : Nil
        puts "Built #{manifest.name} #{manifest.version}"
        puts "  domains:        #{envelope.domains.map(&.name).join(", ")}"
        puts "  role templates: #{envelope.role_templates.size}"
        puts "  roles:          #{envelope.roles.size}"
        puts "  apps:           #{envelope.apps.map(&.slug).join(", ")}" unless envelope.apps.empty?
        seed_rows = envelope.seed.size
        puts "  seed rows:      #{seed_rows}" unless seed_rows.zero?
        puts "  archive:        #{written} (#{File.size(written)} bytes)"
        unless ignored.empty?
          listed = ignored.first(5).join(", ")
          more = ignored.size > 5 ? " (and #{ignored.size - 5} more)" : ""
          puts "  note: #{ignored.size} source entr#{ignored.size == 1 ? "y" : "ies"} outside the package layout not included: #{listed}#{more}"
        end
      end
    end
  end
end
