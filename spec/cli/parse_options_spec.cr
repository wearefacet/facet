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
  # `Process.exit` skips the spec runner's `at_exit` hook that would
  # otherwise rebuild the shared template database in the child.
  Process.exit(0)
end

describe Facet::CLI do
  describe ".parse_options" do
    it "refuses invalid options and returns positionals on a healthy parse" do
      results = run_spec_children(".parse_options", [
        {"FACET_PARSE_CHILD" => "unknown"},
        {"FACET_PARSE_CHILD" => "missing_value"},
        {"FACET_PARSE_CHILD" => "positional"},
      ])

      # refuses an unknown option with one line and the usage block, exit 1
      code, _stdout, stderr = results[0]
      code.should eq(1)
      stderr.should contain("Error: unknown or incomplete option '--nope'.")
      stderr.should contain("Usage: facet demo [options]")
      # No backtrace: a raised OptionParser error would print a Crystal
      # stack frame line here.
      stderr.should_not contain("InvalidOption")
      stderr.should_not contain("from ")

      # refuses an option missing its value the same way
      code2, _stdout2, stderr2 = results[1]
      code2.should eq(1)
      stderr2.should contain("Error: unknown or incomplete option '--workers'.")
      stderr2.should contain("Usage: facet demo [options]")
      stderr2.should_not contain("MissingOption")

      # returns the positional arguments on a healthy parse
      code3, stdout3, _stderr3 = results[2]
      code3.should eq(0)
      stdout3.should contain("positional=crm.Company")
    end
  end
end
