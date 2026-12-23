# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/cli/parse"

# Specs for `Facet::CLI.parse_options` — the shared refusal path every CLI
# subcommand runs (F09-01).
#
# An unknown or incomplete option must answer one line plus the usage block
# and exit 1. `parse_options` calls `exit`, which would end the spec run, so
# each example re-enters this file through a child process and inspects the
# child's exit code and stderr. The child is selected by an environment
# variable, the same trick `spec/support` helpers use for fork-based checks.

# Runs this spec file in a child process with `FACET_PARSE_CHILD` set to
# *case_name*, and returns `{exit_code, stdout, stderr}`.
#
# `Process.executable_path` is the compiled spec binary, not `crystal`, so
# the child runs the binary directly. `--example` narrows it to this
# describe block, so the child never re-enters the child-only `case` twice.
private def run_parse_child(case_name : String) : {Int32, String, String}
  stdout_io = IO::Memory.new
  stderr_io = IO::Memory.new
  status = Process.run(
    Process.executable_path.not_nil!,
    ["--example", ".parse_options"],
    env: {"FACET_PARSE_CHILD" => case_name},
    output: stdout_io,
    error: stderr_io,
  )
  {status.exit_code, stdout_io.to_s, stderr_io.to_s}
end

# The child half. Never runs in the normal suite (the env var is absent).
case ENV["FACET_PARSE_CHILD"]?
when "unknown"
  Facet::CLI.parse_options(["--nope"]) do |parser|
    parser.banner = "Usage: facet demo [options]"
  end
when "missing_value"
  Facet::CLI.parse_options(["--workers"]) do |parser|
    parser.banner = "Usage: facet demo [options]"
    parser.on("--workers N", "Workers") { |_| }
  end
when "positional"
  # A healthy parse prints its positionals, then exits before the spec suite
  # runs: the child needs no database, and this example asserts the parser
  # contract only.
  positional = Facet::CLI.parse_options(["crm.Company", "--flag"]) do |parser|
    parser.banner = "Usage: facet demo [options]"
    parser.on("--flag", "A flag") { }
  end
  STDOUT.puts "positional=#{positional.join(",")}"
  STDOUT.flush
  exit 0
end

describe Facet::CLI do
  describe ".parse_options" do
    it "refuses invalid options and returns positionals on a healthy parse" do
      # refuses an unknown option with one line and the usage block, exit 1
      code, _stdout, stderr = run_parse_child("unknown")
      code.should eq(1)
      stderr.should contain("Error: unknown or incomplete option '--nope'.")
      stderr.should contain("Usage: facet demo [options]")
      # No backtrace: a raised OptionParser error would print a Crystal
      # stack frame line here.
      stderr.should_not contain("InvalidOption")
      stderr.should_not contain("from ")

      # refuses an option missing its value the same way
      code2, _stdout2, stderr2 = run_parse_child("missing_value")
      code2.should eq(1)
      stderr2.should contain("Error: unknown or incomplete option '--workers'.")
      stderr2.should contain("Usage: facet demo [options]")
      stderr2.should_not contain("MissingOption")

      # returns the positional arguments on a healthy parse
      code3, stdout3, _stderr3 = run_parse_child("positional")
      code3.should eq(0)
      stdout3.should contain("positional=crm.Company")
    end
  end
end
