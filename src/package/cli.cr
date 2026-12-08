# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"

require "./archive"
require "./checksums"

module Facet
  module Package
    # CLI for the package authoring loop.
    #
    # - `facet package:build <dir> [--output PATH]` — validates a package
    #   source directory (manifest, sections, cross-references, every
    #   domain bundle through the portable reader), assembles the clean
    #   package tree, writes `CHECKSUMS`, and produces the
    #   `{name}-{version}.facet-pkg` zip.
    #
    # The command never writes into the source directory: the staged
    # tree is a temp copy, so the authoring folder stays pristine. The
    # plan's test-instance gate (the build runs the full install plan
    # against an empty test database) joins when the plan service
    # exists — see `doc/plans/marketplace-v1.md` §4.8.
    module CLI
      # Parsed `package:build` arguments.
      record BuildOptions,
        source : String,
        output : String?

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
