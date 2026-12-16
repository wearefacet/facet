# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "yaml"

require "./constraint"

module Facet
  module Package
    # Raised for every operator-facing package failure: a malformed
    # manifest, a broken CHECKSUMS file, an unreadable archive. The
    # message is a complete one-liner — the CLI and the install job print
    # it as-is, never a backtrace (the B-26 convention of the portable
    # domain reader).
    class Error < ::Exception
    end

    # The package manifest — `package.yml` at the package root.
    #
    # The manifest is the **envelope** around one or more unchanged
    # `format_version: 2` domain bundles (plan §3, format decision): the
    # bundle keeps no package fields, and the manifest keeps no bundle
    # fields. One format bump never drags the other.
    #
    # Parsing is strict and hand-rolled, in the spirit of the bundle
    # reader's `parse_bundle_yml`:
    #
    # - every required field is checked, with the field named;
    # - unknown top-level keys and unknown keys inside `provides` /
    #   `requires` are refused — a typo like `requres:` must fail the
    #   build, not silently drop a requirement;
    # - `name` matches `[a-z][a-z0-9-]*`, `version` is strict semver
    #   `major.minor.patch`, and `facet` / `migrates_from` parse under
    #   `Constraint`'s comparator grammar;
    # - `requires.packages` must be empty in v1 (plan §8, D5 — no
    #   package dependency graph).
    struct Manifest
      # The manifest format version. Bumped only on a breaking change to
      # the manifest schema; the reader refuses any other value.
      FORMAT = 1

      # Package name grammar: lowercase, starts with a letter, then
      # lowercase letters, digits, and dashes. Globally unique in the
      # registry (plan §4.1).
      NAME_RE = /\A[a-z][a-z0-9-]*\z/

      getter name : String
      getter version : String
      getter title : String
      getter summary : String
      getter publisher : String
      getter license : String
      getter facet : String
      getter provides_domains : Array(String)
      getter provides_role_templates : Array(String)
      getter provides_apps : Array(String)
      getter requires_domains : Array(String)
      getter requires_packages : Array(String)
      getter migrates_from : String?

      def initialize(
        @name : String,
        @version : String,
        @title : String,
        @summary : String,
        @publisher : String,
        @license : String,
        @facet : String,
        @provides_domains : Array(String),
        @provides_role_templates : Array(String),
        @provides_apps : Array(String),
        @requires_domains : Array(String),
        @requires_packages : Array(String),
        @migrates_from : String?,
      )
      end

      # Parses `package.yml` content. `path` names the file in error
      # messages so a hand-edited manifest reports where it broke. The
      # parse is a sequence of small field-group readers (identity,
      # descriptors, provides, requires) — each one owns its checks, so
      # an error names the field group it came from.
      def self.parse(content : String, path : String = "package.yml") : Manifest
        fields = parse_fields(content, path)
        check_unknown_keys(fields, path)
        check_format(fields, path)

        name, version = parse_identity(fields, path)
        title, summary, publisher, license, facet = parse_descriptors(fields, path)
        provides_domains, provides_role_templates, provides_apps = parse_provides(fields, path)
        requires_domains, requires_packages = parse_requires(fields, path)
        migrates_from = parse_migrates_from(fields, path)

        overlap = provides_domains & requires_domains
        unless overlap.empty?
          raise Error.new("#{path}: domain(s) #{overlap.join(", ")} appear in both provides.domains and requires.domains")
        end

        Manifest.new(
          name: name,
          version: version,
          title: title,
          summary: summary,
          publisher: publisher,
          license: license,
          facet: facet,
          provides_domains: provides_domains,
          provides_role_templates: provides_role_templates,
          provides_apps: provides_apps,
          requires_domains: requires_domains,
          requires_packages: requires_packages,
          migrates_from: migrates_from,
        )
      end

      # Parses the manifest file at `path`.
      def self.parse_file(path : String) : Manifest
        unless File.file?(path)
          raise Error.new("#{path}: file does not exist — not a package source directory")
        end
        parse(File.read(path), path)
      end

      # The default on-disk / in-registry package file name:
      # `{name}-{version}.facet-pkg` (plan §4.1).
      def self.file_name(name : String, version : String) : String
        "#{name}-#{version}.facet-pkg"
      end

      # The default on-disk / in-registry package file name:
      # `{name}-{version}.facet-pkg` (plan §4.1).
      def file_name : String
        Manifest.file_name(name, version)
      end

      # ── Parse stages ──────────────────────────────────────────────

      # YAML-parses the manifest and returns its string-keyed field map.
      # A non-string key (an int, a bool) is refused — the unknown-key
      # check below relies on string keys.
      private def self.parse_fields(content : String, path : String) : Hash(String, YAML::Any)
        parsed = begin
          YAML.parse(content)
        rescue ex : YAML::ParseException
          raise Error.new("#{path}: line #{ex.line_number}: #{ex.message}")
        end

        hash = begin
          parsed.as_h
        rescue TypeCastError
          raise Error.new("#{path}: the manifest must be a YAML mapping")
        end

        fields = {} of String => YAML::Any
        hash.each do |key, value|
          unless key.raw.is_a?(String)
            raise Error.new("#{path}: manifest keys must be strings (got #{key.raw.inspect})")
          end
          fields[key.as_s] = value
        end
        fields
      end

      # Refuses any top-level field the schema does not name — a typo
      # like `requres:` must fail the build, not silently drop a
      # requirement.
      private def self.check_unknown_keys(fields : Hash(String, YAML::Any), path : String) : Nil
        known = %w[format name version title summary publisher license facet
          provides requires migrates_from]
        unknown = fields.keys.reject { |key| known.includes?(key) }
        unless unknown.empty?
          raise Error.new("#{path}: unknown manifest field(s): #{unknown.sort.join(", ")}")
        end
      end

      private def self.check_format(fields : Hash(String, YAML::Any), path : String) : Nil
        format = read_int(fields, "format", path)
        unless format == FORMAT
          raise Error.new("#{path}: unsupported manifest format #{format} (expected #{FORMAT})")
        end
      end

      # Reads `name` and `version`, with their grammars.
      private def self.parse_identity(fields : Hash(String, YAML::Any), path : String) : {String, String}
        name = read_string(fields, "name", path)
        unless name.matches?(NAME_RE)
          raise Error.new("#{path}: invalid name '#{name}' — must match #{NAME_RE} (lowercase, starts with a letter)")
        end

        version = read_string(fields, "version", path)
        begin
          Constraint.parse_version(version)
        rescue ex : Error
          raise Error.new("#{path}: #{ex.message}")
        end

        {name, version}
      end

      # Reads the catalogue-facing strings and the `facet` range.
      private def self.parse_descriptors(fields : Hash(String, YAML::Any), path : String) : {String, String, String, String, String}
        title = read_string(fields, "title", path)
        summary = read_string(fields, "summary", path)
        publisher = read_string(fields, "publisher", path)
        license = read_string(fields, "license", path)

        facet = read_string(fields, "facet", path)
        begin
          Constraint.validate!(facet)
        rescue ex : Error
          raise Error.new("#{path}: facet: #{ex.message}")
        end

        {title, summary, publisher, license, facet}
      end

      # Reads the `provides` mapping. `provides.domains` is required and
      # non-empty — v1 packages are domain carriers (plan §4.1). The
      # per-entry grammars run before de-duplication, so a malformed name
      # is reported even when a duplicate would have masked it.
      private def self.parse_provides(fields : Hash(String, YAML::Any), path : String) : {Array(String), Array(String), Array(String)}
        provides = read_mapping(fields, "provides", path)
        unless provides
          raise Error.new("#{path}: manifest is missing the required mapping field: provides")
        end

        provides_domains = read_string_list(provides, "domains", "#{path} provides") || [] of String
        if provides_domains.empty?
          raise Error.new("#{path}: provides.domains must list at least one domain (v1 packages are domain carriers)")
        end
        provides_domains.each { |domain| check_name(domain, "#{path}: provides.domains") }

        provides_role_templates = read_string_list(provides, "role_templates", "#{path} provides") || [] of String
        provides_role_templates.each { |template| check_name(template, "#{path}: provides.role_templates") }

        provides_apps = read_string_list(provides, "apps", "#{path} provides") || [] of String
        provides_apps.each { |slug| check_slug(slug, "#{path}: provides.apps") }

        unknown_provides = provides.keys.reject { |key| %w[domains role_templates apps].includes?(key) }
        unless unknown_provides.empty?
          raise Error.new("#{path}: unknown provides field(s): #{unknown_provides.sort.join(", ")}")
        end

        {dedupe(provides_domains), dedupe(provides_role_templates), dedupe(provides_apps)}
      end

      # Reads the `requires` mapping. `requires.packages` must be empty
      # in v1 — the field exists so a future format can fill it without
      # a manifest break (plan §8, D5: no package dependency graph).
      private def self.parse_requires(fields : Hash(String, YAML::Any), path : String) : {Array(String), Array(String)}
        requires = read_mapping(fields, "requires", path)
        return {[] of String, [] of String} unless requires

        requires_domains = read_string_list(requires, "domains", "#{path} requires") || [] of String
        requires_domains.each { |domain| check_name(domain, "#{path}: requires.domains") }

        requires_packages = read_string_list(requires, "packages", "#{path} requires") || [] of String
        unless requires_packages.empty?
          raise Error.new("#{path}: requires.packages must be empty in v1 — package dependencies are not supported (got #{requires_packages.join(", ")})")
        end

        unknown_requires = requires.keys.reject { |key| %w[domains packages].includes?(key) }
        unless unknown_requires.empty?
          raise Error.new("#{path}: unknown requires field(s): #{unknown_requires.sort.join(", ")}")
        end

        {dedupe(requires_domains), requires_packages}
      end

      # Reads the optional `migrates_from` range.
      private def self.parse_migrates_from(fields : Hash(String, YAML::Any), path : String) : String?
        migrates_from = read_string_opt(fields, "migrates_from", path)
        return nil unless migrates_from

        begin
          Constraint.validate!(migrates_from)
        rescue ex : Error
          raise Error.new("#{path}: migrates_from: #{ex.message}")
        end
        migrates_from
      end

      # ── Field readers ─────────────────────────────────────────────────

      private def self.read_int(fields : Hash(String, YAML::Any), key : String, path : String) : Int32
        raw = fields[key]?
        value = raw.try(&.raw)
        unless value.is_a?(Int64)
          raise Error.new("#{path}: manifest is missing the required integer field: #{key}")
        end
        value.to_i
      end

      private def self.read_string(fields : Hash(String, YAML::Any), key : String, path : String) : String
        raw = fields[key]?
        value = raw.try(&.raw)
        if value.nil?
          raise Error.new("#{path}: manifest is missing the required string field: #{key}")
        end
        unless value.is_a?(String)
          raise Error.new("#{path}: manifest field #{key} must be a string (got #{value.inspect}) — quote it if YAML parses it as a number or boolean")
        end
        if value.empty?
          raise Error.new("#{path}: manifest field #{key} must not be empty")
        end
        value
      end

      private def self.read_string_opt(fields : Hash(String, YAML::Any), key : String, path : String) : String?
        raw = fields[key]?
        value = raw.try(&.raw)
        return nil if value.nil?
        if value.is_a?(String) && !value.empty?
          value
        else
          raise Error.new("#{path}: manifest field #{key} must be a non-empty string when present")
        end
      end

      private def self.read_mapping(fields : Hash(String, YAML::Any), key : String, path : String) : Hash(String, YAML::Any)?
        raw = fields[key]?
        return nil if raw.nil? || raw.raw.nil?
        mapping = raw.as_h?
        unless mapping
          raise Error.new("#{path}: manifest field #{key} must be a mapping")
        end
        coerced = {} of String => YAML::Any
        mapping.each do |key_, value|
          unless key_.raw.is_a?(String)
            raise Error.new("#{path}: #{key} keys must be strings")
          end
          coerced[key_.as_s] = value
        end
        coerced
      rescue TypeCastError
        raise Error.new("#{path}: manifest field #{key} must be a mapping")
      end

      # Reads an optional string-array field. `nil` when the key is
      # absent; a present-but-wrong-type value is an error.
      private def self.read_string_list(mapping : Hash(String, YAML::Any), key : String, context : String) : Array(String)?
        raw = mapping[key]?
        return nil if raw.nil? || raw.raw.nil?
        list = raw.as_a?
        unless list
          raise Error.new("#{context}.#{key} must be a list of strings")
        end
        list.map do |item|
          value = item.raw
          if value.is_a?(String) && !value.empty?
            value
          else
            raise Error.new("#{context}.#{key} must contain only non-empty strings (got #{value.inspect})")
          end
        end
      rescue TypeCastError
        raise Error.new("#{context}.#{key} must be a list of strings")
      end

      # The grammar for domain and role-template names: the same shape
      # the domain system uses for a domain id (lowercase identifier).
      private def self.check_name(value : String, context : String) : Nil
        unless value.matches?(/\A[a-z][a-z0-9_]*\z/)
          raise Error.new("#{context}: invalid name '#{value}' — lowercase letters, digits, and underscores, starting with a letter")
        end
      end

      # The grammar for app slugs — looser than domain names: lowercase
      # letters, digits, dashes, and underscores.
      private def self.check_slug(value : String, context : String) : Nil
        unless value.matches?(/\A[a-z][a-z0-9_-]*\z/)
          raise Error.new("#{context}: invalid slug '#{value}' — lowercase letters, digits, dashes, and underscores, starting with a letter")
        end
      end

      # De-duplicates while keeping order. A repeated entry is an
      # authoring mistake but is not fatal — the list semantics are a
      # set, and the build's cross-checks catch real conflicts.
      private def self.dedupe(values : Array(String)) : Array(String)
        seen = Set(String).new
        values.select { |value| seen.add?(value) }
      end
    end
  end
end
