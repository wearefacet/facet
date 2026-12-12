# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "set"
require "./permission"
require "./template_merge"
require "./role_composition"

module Facet
  module RBAC
    # Dry-run impact of a proposed `iam.RoleTemplate` content on every
    # composed role that references it.
    #
    # The editor calls this before saving a used template. It answers, per
    # affected role: the lines added and removed, the visible tags added
    # and removed, the member count, and whether the change widens the
    # role. No write — the caller decides whether to require a `reason`.
    module RoleTemplateImpact
      # `proposed_content` is the template's full proposed content — what
      # the document would hold after the write. The caller resolves its
      # proposal per its own door first: the HTTP dry run applies the
      # write plane's merge-patch semantics over the stored template
      # (`Document::Update.merge_patch` — missing = unchanged, `null`
      # removes), the package upgrade passes the bundle's replacement
      # content as-is.
      def self.call(
        db : DB::Connection,
        template_name : String,
        proposed_content : JSON::Any,
      ) : JSON::Any
        roles = RoleComposition.referencing_roles(db, template_name)
        entries = roles.map do |role_id|
          refs = RoleComposition.role_template_refs(db, role_id)
          current = merge_for(db, refs, template_name, nil)
          proposed = merge_for(db, refs, template_name, proposed_content)
          role_impact(db, role_id, current, proposed)
        end

        JSON::Any.new({
          "template" => JSON::Any.new(template_name),
          "roles"    => JSON::Any.new(entries),
        } of String => JSON::Any)
      end

      # Merges the role's templates, substituting the proposed content for
      # the named template when given.
      private def self.merge_for(
        db : DB::Connection,
        refs : Array(String),
        template_name : String,
        proposed_content : JSON::Any?,
      ) : TemplateMerge::Merged
        templates = refs.map do |name|
          if name == template_name && proposed_content
            proposed_content
          else
            RoleComposition.load_template(db, name) || JSON::Any.new({} of String => JSON::Any)
          end
        end
        TemplateMerge.merge(templates)
      end

      private def self.role_impact(
        db : DB::Connection,
        role_id : String,
        current : TemplateMerge::Merged,
        proposed : TemplateMerge::Merged,
      ) : JSON::Any
        current_keys = current.permissions.map { |p| line_key(p) }.to_set
        proposed_keys = proposed.permissions.map { |p| line_key(p) }.to_set

        added = proposed.permissions.reject { |p| current_keys.includes?(line_key(p)) }
        removed = current.permissions.reject { |p| proposed_keys.includes?(line_key(p)) }
        tags_added, tags_removed = tag_diff(current.visible_tags, proposed.visible_tags)

        # A role widens when a proposed line is not implied by any current
        # line, or a visible tag is added.
        widens = !added.empty? || !tags_added.empty? ||
                 proposed.permissions.any? { |p| !current.permissions.any? { |c| p.implied_by?(c) } }

        JSON::Any.new({
          "role"          => JSON::Any.new(role_id),
          "members"       => JSON::Any.new(member_count(db, role_id)),
          "lines_added"   => JSON::Any.new(added.map { |p| JSON::Any.new(p.to_h) }),
          "lines_removed" => JSON::Any.new(removed.map { |p| JSON::Any.new(p.to_h) }),
          "tags_added"    => JSON::Any.new(tags_added.map { |t| JSON::Any.new(t) }),
          "tags_removed"  => JSON::Any.new(tags_removed.map { |t| JSON::Any.new(t) }),
          "widens"        => JSON::Any.new(widens),
        } of String => JSON::Any)
      end

      private def self.line_key(p : Permission) : String
        "#{p.action}\u0000#{p.domain}.#{p.path.join(".")}\u0000#{p.scope.sort.join(",")}\u0000#{p.except_paths.sort.join(",")}"
      end

      # Per-key tag diff, rendered as `key:tag` strings.
      private def self.tag_diff(
        current : Hash(String, Set(String)),
        proposed : Hash(String, Set(String)),
      ) : {Array(String), Array(String)}
        added = [] of String
        removed = [] of String
        (current.keys | proposed.keys).each do |key|
          c = current[key]? || Set(String).new
          p = proposed[key]? || Set(String).new
          (p - c).each { |t| added << "#{key}:#{t}" }
          (c - p).each { |t| removed << "#{key}:#{t}" }
        end
        {added.sort, removed.sort}
      end

      # The number of live accounts holding the role.
      private def self.member_count(db : DB::Connection, role_id : String) : Int64
        db.query_one(
          "SELECT count(*) FROM projections WHERE domain = 'iam' AND doc_type = 'Account' " \
          "AND deleted_at IS NULL AND content->'roles' @> $1::jsonb",
          [role_id].to_json,
          as: Int64,
        )
      end
    end
  end
end
