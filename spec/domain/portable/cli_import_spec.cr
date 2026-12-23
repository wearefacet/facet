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

# F09-N6 — `facet domain:import` on a bundle with a malformed document
# shard. The bulk path reads the shards inside `Import.call`, so the
# reader's `Archive::Error` must reach the CLI's one-line rescue instead of
# the top level (B-26: never a Crystal backtrace).
#
# `run_import` calls `abort`, which ends the process, so the example
# re-enters this file through a child process and inspects the child's exit
# code and stderr — the same trick `spec/cli/parse_options_spec.cr` uses.

# Runs this spec file in a child process with `FACET_CLI_IMPORT_CHILD` set to
# the bundle path, and returns `{exit_code, stdout, stderr}`. The child
# inherits `DATABASE_URL`, so it reads the same worker database the parent
# seeded the bundle from.
private def run_import_child(bundle_path : String) : {Int32, String, String}
  stdout_io = IO::Memory.new
  stderr_io = IO::Memory.new
  status = Process.run(
    Process.executable_path.not_nil!,
    ["--example", ".run_import"],
    env: {"FACET_CLI_IMPORT_CHILD" => bundle_path},
    output: stdout_io,
    error: stderr_io,
  )
  {status.exit_code, stdout_io.to_s, stderr_io.to_s}
end

# The child half. Never runs in the normal suite (the env var is absent).
# `run_import` aborts on the malformed shard; the `exit` covers the
# unexpected success path so the child never falls through to the examples.
if child_bundle = ENV["FACET_CLI_IMPORT_CHILD"]?
  # Child process: the CLI runs before any example, so it needs an explicit
  # resource context. The parent owns the worker database via DATABASE_URL.
  SpecResourceContext.suite do
    exit Facet::Domain::Portable::CLI.run_import([child_bundle, "--into", "clidst"])
  end
end

describe Facet::Domain::Portable::CLI do
  describe ".run_import", tags: "db" do
    it "reports a malformed document shard as one line, never a backtrace" do
      dir = File.join(Dir.tempdir, "facet-portable-cli-#{Random::Secure.hex(8)}")
      Dir.mkdir_p(dir)
      begin
        bundle_path = File.join(dir, "bundle")
        with_db do |db|
          portable_reseed_core(db)
          portable_seed_doc_shaped_domain(db, "clisrc")
          bundle = Facet::Domain::Portable::Export.call(db, "clisrc", with_documents: true)
            .as(Facet::Domain::Portable::Export::Result).bundle
          begin
            Facet::Domain::Portable::Archive.write(bundle, bundle_path)
          ensure
            bundle.close
          end
        end

        # One shard line loses its closing brace. `Archive.read` stays
        # lazy, so the reader raises inside `Import.call` — the path the
        # CLI rescue must cover.
        shard = File.join(bundle_path, "documents", "clisrc.Widget", "00000.jsonl")
        File.write(shard, %({"id": "clisrc.Widget.1", "content": {}\n))

        code, _stdout, stderr = run_import_child(bundle_path)

        code.should eq(1)
        stderr.should contain("Error importing '#{bundle_path}'")
        stderr.should contain("line 1")
        # The B-26 contract: no Crystal backtrace reaches the operator.
        stderr.should_not contain("Unhandled exception")
        stderr.should_not contain("src/domain/portable")

        # Phase A rolled back: the target domain never landed.
        with_db do |db|
          Facet::Util::Projections.exists?(db, "core", "Domain", "clidst").should be_false
        end
      ensure
        FileUtils.rm_r(dir) if Dir.exists?(dir)
      end
    end
  end
end
