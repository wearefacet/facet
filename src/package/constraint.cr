# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Package
    # Version-range expressions used by the package manifest.
    #
    # Two manifest fields carry one: `facet` ("this release needs a Facet
    # in this range") and `migrates_from` ("installed package versions
    # this release upgrades in one step"). Both use the same small
    # grammar — a whitespace- and/or comma-separated list of comparators:
    #
    # ```text
    # >=0.3.0 <0.5.0        # the documented shape
    # =1.2.0                # exact
    # 1.2.0                 # exact (bare version)
    # >1.0.0,<=2.0.0        # commas are separators too
    # ```
    #
    # Supported operators: `>=`, `<=`, `>`, `<`, `=`, and the bare form
    # (exact equality). A version is strictly `major.minor.patch` — three
    # integer segments, no pre-release or build suffix in v1. The registry
    # is first-party and curated (plan §1); a richer grammar adds surface
    # without a customer. A future format bump can extend the grammar.
    #
    # An empty comparator list matches nothing, so a malformed expression
    # never widens a check.
    module Constraint
      # One parsed version triple.
      record Version, major : Int32, minor : Int32, patch : Int32 do
        include Comparable(Version)

        def <=>(other : Version) : Int32
          {major, minor, patch} <=> {other.major, other.minor, other.patch}
        end

        def to_s(io : IO) : Nil
          io << major << '.' << minor << '.' << patch
        end
      end

      # One comparator: an operator and the version it tests against.
      private record Comparator,
        operator : Symbol,
        version : Version do
        # True when `candidate` satisfies this comparator. An unknown
        # operator (impossible after `parse`) fails closed.
        def satisfied_by?(candidate : Version) : Bool
          cmp = candidate <=> version
          case operator
          when :gte then cmp >= 0
          when :lte then cmp <= 0
          when :gt  then cmp > 0
          when :lt  then cmp < 0
          when :eq  then cmp == 0
          else           false
          end
        end
      end

      # The strict version shape: three integer segments. The regex also
      # anchors the whole token, so `1.2.3.4` or `1.2` never parse.
      VERSION_RE = /\A(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)\z/

      # Parses one version token. Raises `Error` when the token does not
      # carry the strict `major.minor.patch` shape — the message names the
      # token so the manifest author can fix the line.
      def self.parse_version(token : String) : Version
        match = token.match(VERSION_RE)
        unless match
          raise Error.new("invalid version '#{token}' — expected major.minor.patch (for example 1.2.0)")
        end
        Version.new(match[1].to_i, match[2].to_i, match[3].to_i)
      end

      # Parses a range expression into a comparator list. Raises `Error`
      # on an unknown operator, a malformed version, or an empty
      # expression.
      def self.parse(expression : String) : Array(Comparator)
        tokens = expression.split(/[,\s]+/).reject(&.empty?)
        if tokens.empty?
          raise Error.new("empty version range — expected at least one comparator (for example '>=0.3.0 <0.5.0')")
        end

        tokens.map do |token|
          operator, version_token = split_operator(token)
          Comparator.new(operator, parse_version(version_token))
        end
      end

      # True when `version` satisfies every comparator of `expression`.
      # A parse failure returns `false` — callers that need the reason
      # parse the expression themselves.
      def self.satisfied?(expression : String, version : String) : Bool
        candidate = parse_version(version)
        parse(expression).all?(&.satisfied_by?(candidate))
      rescue Error
        false
      end

      # Validates an expression without keeping the parsed value. Raises
      # `Error` with the parse problem — used by `Manifest.parse` so a
      # bad range is caught when the manifest loads, not at check time.
      def self.validate!(expression : String) : Nil
        parse(expression)
        nil
      end

      # Splits one token into its operator and version. Accepts the five
      # operator prefixes and the bare (exact) form.
      private def self.split_operator(token : String) : {Symbol, String}
        case token
        when /\A>=/ then {:gte, token[2..]}
        when /\A<=/ then {:lte, token[2..]}
        when /\A>/  then {:gt, token[1..]}
        when /\A</  then {:lt, token[1..]}
        when /\A=/  then {:eq, token[1..]}
        else             {:eq, token}
        end
      end
    end
  end
end
