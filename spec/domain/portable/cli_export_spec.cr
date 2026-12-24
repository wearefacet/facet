# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"
require "file_utils"

require "../../../src/domain"
require "../../../src/domain/portable"
require "../../../src/doctype"
require "../../../src/doctype/seed"
require "../../../src/document"
require "../../../src/mutation/client"

# F09-N9 — a definition-only `facet domain:export --output PATH` must write
# the bundle for every output form (`.tar.gz`, `.zip`, directory).
#
# `run_export` closes the database singleton, so the example re-enters this
# file through a child process and inspects the archive the child wrote —
# the same trick `cli_import_spec.cr` uses.

# The child half. Never runs in the normal suite (the env var is absent).
if child_args = ENV["FACET_CLI_EXPORT_CHILD"]?
  # Child process: the CLI runs before any example, so it needs an explicit
  # resource context. The parent owns the worker database via DATABASE_URL.
  # `Process.exit` skips the spec runner's `at_exit` hook that would
  # otherwise rebuild the shared template database in every child.
  SpecResourceContext.suite do
    child_exit_status = Facet::Domain::Portable::CLI.run_export(Array(String).from_json(child_args))
    STDOUT.flush
    STDERR.flush
    Process.exit(child_exit_status)
  end
end

describe Facet::Domain::Portable::CLI do
  describe ".run_export", tags: "db" do
    it "writes the bundle for a definition-only export in all output forms" do
      dir = File.join(Dir.tempdir, "facet-portable-cli-export-#{Random::Secure.hex(8)}")
      Dir.mkdir_p(dir)
      begin
        with_db do |db|
          portable_reseed_core(db)
          portable_seed_doc_shaped_domain(db, "clisrc")
        end

        targets = [
          {"tar.gz", File.join(dir, "bundle.tar.gz")},
          {"zip", File.join(dir, "bundle.zip")},
          {"directory", File.join(dir, "bundle")},
        ]
        results = run_spec_children(".run_export", targets.map do |_label, path|
          {"FACET_CLI_EXPORT_CHILD" => ["clisrc", "--output", path].to_json}
        end)

        targets.each_with_index do |(label, path), idx|
          code, stdout, stderr = results[idx]

          code.should eq(0), "#{label}: stderr=#{stderr}"
          stdout.should contain("[clisrc] Exported to #{path}")

          if label == "directory"
            Dir.exists?(path).should be_true
          else
            File.exists?(path).should be_true
            File.size(path).should be > 0
          end

          loaded = Facet::Domain::Portable::Archive.read(path)
          loaded.source_domain.should eq("clisrc")
          loaded.doctypes.map { |entry| entry[:doctype] }.should contain("clisrc.Widget")
          loaded.documents.each_doctype { |_| fail "definition-only export must carry no documents" }
        end
      ensure
        FileUtils.rm_r(dir) if Dir.exists?(dir)
      end
    end
  end
end
