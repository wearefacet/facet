# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Domain
    module Portable
      # Map-based domain-segment rewriting, shared by the single-domain
      # import (`Import`) and the multi-domain package installer
      # (`Package::Install`).
      #
      # The primitives rewrite the leading `{domain}.` segment of a string
      # per `map` (`{source => target}`), one pass: a value is matched at
      # most once, so a map like `{"crm" => "sales", "sales" => "crm2"}`
      # can never double-rewrite (`crm.x` → `sales.x`, never `crm2.x`).
      # The match is by *segment* — the value is split on the first `.`
      # and the whole segment must equal a key — never by string prefix,
      # so a doctype named `crm.crm` or a domain `crmFoo` is untouched.
      #
      # A value with no `.` (a bare domain name, a bare id) never rewrites:
      # the pair-based callers never matched those either. References
      # outside the map (cross-package doctypes, `iam.*`, `*.*` wildcards)
      # pass through untouched — Facet documents may reference objects
      # that do not exist yet (see `doc/backend/portable-domains.md` →
      # Cross-domain references).
      module Rewrite
        # Rewrites `value`'s leading domain segment when the map names it.
        # The single primitive every other helper bottoms out in.
        def self.leading_segment(value : String, map : Hash(String, String)) : String
          segment, dot, rest = value.partition('.')
          # `partition` hands back the separator itself as `dot` and the
          # text after it as `rest` — the rewrite must carry both, or the
          # dot between the domain and the rest is lost.
          return value if dot.empty?
          replacement = map[segment]?
          replacement ? replacement + dot + rest : value
        end

        # Recursively rewrites every string leaf's leading domain segment
        # — document `content` and `meta` both flow through this walk.
        # Non-string leaves pass through untouched.
        def self.any_strings(value : JSON::Any, map : Hash(String, String)) : JSON::Any
          return value if map.empty?
          case raw = value.raw
          when Hash(String, JSON::Any)
            h = {} of String => JSON::Any
            raw.each { |k, v| h[k] = any_strings(v, map) }
            JSON::Any.new(h)
          when Array(JSON::Any)
            a = [] of JSON::Any
            raw.each { |v| a << any_strings(v, map) }
            JSON::Any.new(a)
          when String
            JSON::Any.new(leading_segment(raw, map))
          else
            value
          end
        end

        # Rewrites a `iam.RoleTemplate` content: every `permissions[].on`
        # path, every `permissions[].except[]` path, and every
        # `visible_tags` map key whose leading segment is mapped becomes
        # the target. A missed `except` entry would leave the renamed line
        # excluding a target that no longer exists; a missed `visible_tags`
        # key would drop field visibility for the renamed domain.
        def self.template_content(content : JSON::Any, map : Hash(String, String)) : JSON::Any
          return content if map.empty?
          h = content.as_h? || return content
          h = h.dup

          lines = h["permissions"]?.try(&.as_a?)
          if lines
            h["permissions"] = JSON::Any.new(lines.map { |line| template_line(line, map) })
          end

          tags_h = h["visible_tags"]?.try(&.as_h?)
          if tags_h
            rewritten = {} of String => JSON::Any
            tags_h.each do |key, value|
              rewritten[leading_segment(key, map)] = value
            end
            h["visible_tags"] = JSON::Any.new(rewritten)
          end

          JSON::Any.new(h)
        end

        # Rewrites one permission line's `on` path and `except[]` entries.
        # A non-mapping line, a non-string `on`, or a non-array `except`
        # is left untouched — the authoring gate refuses the malformed
        # shapes downstream with a named row error.
        def self.template_line(line : JSON::Any, map : Hash(String, String)) : JSON::Any
          return line if map.empty?
          h = line.as_h?
          return line unless h
          h = h.dup
          on_value = h["on"]?
          if on_value
            h["on"] = path_value(on_value, map)
          end
          except_arr = h["except"]?.try(&.as_a?)
          if except_arr
            h["except"] = JSON::Any.new(except_arr.map { |e| path_value(e, map) })
          end
          JSON::Any.new(h)
        end

        # Rewrites one string-valued path node, leaving any non-string
        # node untouched.
        def self.path_value(value : JSON::Any, map : Hash(String, String)) : JSON::Any
          return value if map.empty?
          s = value.as_s?
          return value unless s
          JSON::Any.new(leading_segment(s, map))
        end
      end
    end
  end
end
