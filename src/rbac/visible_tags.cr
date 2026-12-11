# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "set"

module Facet
  module RBAC
    # Per-doctype field-tag visibility for a role.
    #
    # A role's `visible_tags` is a map keyed by doctype path. Keys use the
    # permission `on` grammar: `*.*` (every doctype), `domain.*` (every
    # doctype in a domain), `domain.Doctype`, or `domain.Doctype.Child`.
    # The effective tag set for a doctype is the union of every entry whose
    # key matches it (prefix-match, like `on`). Entries only add.
    #
    #   visible_tags:
    #     "*.*":         [default]
    #     "hr.Employee": [salary, personal]
    #     "crm.*":       [finance]
    #
    # The admin wildcard is `{"*.*": ["*"]}`. A role with no `visible_tags`
    # reads as `{"*.*": ["default"]}` — fail closed: only untagged fields
    # are visible.
    #
    # The legacy array form (`[default]`) is still accepted on read and is
    # normalised to `{"*.*": [default]}`. The migration rewrites stored
    # roles to the map form; the tolerant reader keeps a rollback replay of
    # a pre-migration mutation from failing.
    struct VisibleTags
      # The wildcard tag that emits every field.
      WILDCARD_TAG = "*"

      # The default tag set when a role declares none.
      DEFAULT_TAGS = Set{"default"}

      # The wildcard key that matches every doctype.
      WILDCARD_KEY = "*.*"

      getter entries : Hash(String, Set(String))

      def initialize(@entries : Hash(String, Set(String)))
      end

      # The fail-closed default: only untagged fields are visible.
      def self.default : self
        new({WILDCARD_KEY => DEFAULT_TAGS})
      end

      # Wraps a bare tag set as the wildcard entry — the legacy array form.
      def self.from_set(tags : Set(String)) : self
        new({WILDCARD_KEY => tags})
      end

      # Parses a raw `visible_tags` value. Accepts the canonical map form
      # (string → array of strings) and the legacy array form (normalised to
      # the `*.*` entry). A missing or malformed value reads as the
      # fail-closed default.
      def self.from_json(raw : JSON::Any?) : self
        return default if raw.nil?

        case raw.raw
        when Array
          from_set(Set.new(raw.as_a.compact_map(&.as_s?)))
        when Hash
          entries = {} of String => Set(String)
          raw.as_h.each do |key, value|
            next unless arr = value.as_a?
            entries[key] = Set.new(arr.compact_map(&.as_s?))
          end
          entries.empty? ? default : new(entries)
        else
          default
        end
      end

      # The union of every entry whose key matches the target doctype path.
      def tags_for(domain : String, path : Array(String)) : Set(String)
        result = Set(String).new
        @entries.each do |key, tags|
          result.concat(tags) if self.class.key_matches?(key, domain, path)
        end
        result
      end

      # True when the `*.*` entry carries the wildcard tag — the role sees
      # every field on every doctype.
      def wildcard? : Bool
        @entries[WILDCARD_KEY]?.try(&.includes?(WILDCARD_TAG)) || false
      end

      # The canonical map form (keys sorted, tags sorted) for the wire.
      def to_h : Hash(String, Array(String))
        h = {} of String => Array(String)
        @entries.each { |key, tags| h[key] = tags.to_a.sort }
        h
      end

      # True when a `visible_tags` key matches a target doctype path.
      # `*.*` matches everything; `domain.*` matches every doctype in the
      # domain; a concrete key prefix-matches like `on`.
      def self.key_matches?(key : String, domain : String, path : Array(String)) : Bool
        parts = key.split('.')
        return false if parts.size < 2
        kdomain = parts[0]
        kpath = parts[1..]

        return true if kdomain == "*" && kpath == ["*"]
        return false unless kdomain == "*" || kdomain == domain
        return false if kpath.size > path.size
        kpath.zip(path).all? { |k, p| k == "*" || k == p }
      end
    end
  end
end
