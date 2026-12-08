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
    # - `facet package:install <path> [--into a=b,...] [--roles x,y]` —
    #   verifies and installs a package archive (or directory) into the
    #   database `DATABASE_URL` points at. The plan screen prints first;
    #   the install then runs in one transaction.
    #
    # The build command never writes into the source directory: the
    # staged tree is a temp copy, so the authoring folder stays pristine.
    # The plan's test-instance gate (the build runs the full install plan
    # against an empty test database) joins when the plan service exists
    # — see `doc/plans/marketplace-v1.md` §4.8.
    module CLI
      # Parsed `package:build` arguments.
      record BuildOptions,
        source : String,
        output : String?

      # Parsed `package:install` arguments.
      record InstallOptions,
        path : String,
        into : Hash(String, String),
        roles : Array(String)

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

        envelope = begin
          Archive.read(options.path)
        rescue ex : Error
          abort "Error reading '#{options.path}': #{ex.message}"
        end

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
      end

      # Parses `package:install` arguments. `--into` accepts a
      # comma-separated `provided=target` list; `--roles` a
      # comma-separated list of suggested-role names to create.
      private def self.parse_install_args(args : Array(String)) : InstallOptions
        into_raw : String? = nil
        roles_raw : String? = nil

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: facet package:install <path> [--into provided=target,...] [--roles name,...]"
          opts.on("--into MAP", "Rename provided domains: comma-separated provided=target pairs (e.g. crm=crm2)") do |value|
            into_raw = value
          end
          opts.on("--roles NAMES", "Create these suggested roles: comma-separated role names") do |value|
            roles_raw = value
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
          abort "Usage: facet package:install <path> [--into provided=target,...] [--roles name,...]\nError: a package path is required"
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
        InstallOptions.new(positional.first, into, roles)
      end

      # The review screen — what the package will land and under which
      # names, before anything is written.
      private def self.print_install_plan(plan : Install::Plan) : Nil
        puts "Installing package:"
        plan.domains.each do |pair|
          arrow = pair[:target] == pair[:provided] ? "" : "  (renamed)"
          puts "  domain:   #{pair[:provided]} -> #{pair[:target]}#{arrow}"
        end
        puts "  templates: #{plan.role_templates.join(", ")}" unless plan.role_templates.empty?
        puts "  roles:    #{plan.roles.join(", ")}" unless plan.roles.empty?
        puts "  apps:     #{plan.apps.join(", ")}" unless plan.apps.empty?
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
        seed_rows = envelope.seed.values.sum(&.size)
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
