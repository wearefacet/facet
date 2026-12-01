# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"

# ── CLI argument parsing ───────────────────────────────────────────────────
# One entry point for every CLI subcommand's `OptionParser`, so a bad
# command line gets the same answer everywhere: a one-line error plus the
# usage block, then exit 1 — never a Crystal backtrace.
module Facet
  class CLI
    # Parses *args* with the block and returns the positional arguments.
    #
    # The block sets `parser.banner` and registers the options. It must not
    # install `invalid_option`, `missing_option` or `unknown_args` handlers —
    # this helper owns them.
    #
    # On an unknown option (`--nope`) or an option missing its value
    # (`--workers` with nothing after it), prints `Error: …` and the full
    # usage block, then exits 1. The check runs before any database work, so
    # a typo never reaches a destructive path.
    def self.parse_options(args : Array(String), & : OptionParser ->) : Array(String)
      positional = [] of String

      parser = OptionParser.new do |p|
        p.invalid_option { |opt| refuse_option(opt, p) }
        p.missing_option { |opt| refuse_option(opt, p) }
        p.unknown_args { |pos, _after_dash| positional = pos }
        yield p
      end
      parser.parse(args)

      positional
    end

    # Prints the refusal for *option* plus the usage block of *parser*, then
    # exits 1. Exits directly rather than raising: a raised parser error
    # escapes every `rescue` a CLI puts around the parse and reaches the
    # process as a backtrace.
    private def self.refuse_option(option : String, parser : OptionParser) : NoReturn
      STDERR.puts "Error: unknown or incomplete option '#{option}'."
      STDERR.puts parser
      exit 1
    end
  end
end
