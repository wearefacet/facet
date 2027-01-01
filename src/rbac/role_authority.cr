# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "./permission"
require "./grant"
require "./active_role"
require "./auth_context"
require "./account_loader"
require "./error"
require "../error"
require "../validation_error"
require "../iam/helpers"
require "../iam/role_store"
require "../iam/roles"

module Facet
  module RBAC
    # Caller-authority boundary for the IAM doctypes (`iam.Account`,
    # `iam.Roles`, `iam.RoleTemplate`) and the `app.App` service identity.
    #
    # Every caller-controlled write on those doctypes — document create,
    # update, and delete, named actions, and rollback transitions — passes
    # through one transition API. The elected active role is the caller
    # authority; held roles are never merged (the one-active-role rule).
    # The checks:
    #
    # - **Caller level** — read from the elected role's `level`. A missing
    #   or malformed level denies the write (fail closed). System keeps its
    #   repair path and Preview keeps its existing draft-domain bypass.
    # - **Account assignment** — every role in the final `roles` array must
    #   exist, be live, and have `level ≤ caller level`; `default_role`,
    #   when present, must be a member of `roles`. Same-level lateral
    #   assignment is deliberate policy: a caller may assign an existing
    #   role at or below its level even when that role holds permissions
    #   the caller does not.
    # - **Target protection** — a caller cannot update, delete, or action an
    #   account (or a role) whose *current* ceiling is above its level.
    #   This blocks the `admin.level 100 → 30` lowering attack before any
    #   assignment check runs.
    # - **Role authoring** — the resulting level must not exceed the caller
    #   level; every resulting permission line must be implied by a line
    #   from the previous role or the caller's role (`Permission#implied_by?`);
    #   new visible tags must sit inside the union of previous and caller
    #   tags; the assistant power pair (access + budget) must be implied by
    #   one baseline, never a merge of two, with one repair exception — the
    #   role holding the caller's own active role may always restore its
    #   budget to what the caller's other baselines imply (the assistant
    #   budget lock, B-372); and any unrecognized role-power field that the
    #   write adds or changes is denied until this module learns its
    #   semantics. `name` and `description` are safe metadata.
    # - **App service identity** — an `app.App` write that lands a
    #   `service_role_id` mints a machine identity whose reach is
    #   `grant ∩ role`; the caller may not mint one beyond its own reach.
    #   The pinned role's level must not exceed the caller level, and every
    #   grant line must be implied by the caller's role. A public app (no
    #   `service_role_id`) carries no machine identity — its grants are a
    #   consent ceiling the authorizing user's own role bounds — so it is
    #   outside this check. App-scoped callers are bound by
    #   `App::FieldGuard` (they cannot write the authority-bearing fields)
    #   and are skipped.
    #
    # Denials are `403` `ServiceError`s with structured field or
    # permission-line details. The guard runs after normalization and
    # structural validation and is independent of route-level
    # `skip_authorization` — only the System principal bypasses it.
    module RoleAuthority
      # Role fields with explicit power semantics (plus the safe metadata
      # pair). A Real write that adds or changes any other field is denied.
      KNOWN_ROLE_FIELDS = %w[
        name description level permissions visible_tags
        connectivity assistant_token_budget template_refs derived_from
      ]

      # Role fields any caller may set freely — no authority semantics.
      SAFE_ROLE_FIELDS = %w[name description]

      # The highest authority level of `iam.Roles.level` (0–100). A write to
      # the anonymous role requires this level: the role is served to every
      # credential-less request and every roleless account, so a lower
      # caller must not change or delete it. The role keeps level 0 — this
      # ceiling is the write gate, not the role's granted authority.
      TOP_LEVEL = 100

      # The one entry point. `operation` is one of `create`, `update`,
      # `delete`, `action`. `previous` is the target's current content
      # (`nil` on create); `resulting` is the content the write would land
      # (`nil` on delete). Returns `nil` when the transition is allowed.
      def self.authorize_transition(
        db : DB::Connection,
        operation : String,
        domain : String,
        doc_type : String,
        previous : JSON::Any?,
        resulting : JSON::Any?,
        auth_context : AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.system?
        return nil if auth_context.preview?
        return nil unless authority_target?(domain, doc_type)

        real = auth_context.principal
        return nil unless real.is_a?(Principal::Real)
        caller = real.active_role

        # The app door binds app-scoped callers through `App::FieldGuard`:
        # they cannot write `grants` or `service_role_id` at all, so the
        # authority check applies to operator callers only. It also applies
        # only when the write lands a service identity — a public app carries
        # none, so the caller level is read inside `authorize_app`.
        if {domain, doc_type} == {"app", "App"}
          return nil if auth_context.app_scoped?
          return authorize_app(db, resulting, caller)
        end

        caller_level = caller.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?

        case {domain, doc_type}
        when {"iam", "Account"}
          authorize_account(db, operation, previous, resulting, caller_level)
        when {"iam", "Roles"}
          escapes = assistant_escapes(db, auth_context, caller, previous, resulting)
          authorize_roles(db, operation, previous, resulting, caller, caller_level, escapes)
        when {"iam", "RoleTemplate"}
          authorize_role_template(db, operation, previous, resulting, caller, caller_level)
        else
          nil
        end
      end

      # ── app.App ─────────────────────────────────────────────────────────

      # The app-door authority boundary. An `app.App` write that lands a
      # `service_role_id` mints a machine identity whose reach is
      # `grant ∩ role`; the caller must not be able to mint one beyond its
      # own reach. A public app (no `service_role_id`) carries no machine
      # identity, so it is outside this check — its grants are a consent
      # ceiling the authorizing user's own role bounds at OAuth time.
      #
      # `resulting` is the content the write would land (`nil` on delete).
      private def self.authorize_app(
        db : DB::Connection,
        resulting : JSON::Any?,
        caller : ActiveRole,
      ) : Facet::ServiceError?
        return nil if resulting.nil?
        role_ref = resulting["service_role_id"]?.try(&.as_s?)
        return nil unless role_ref

        caller_level = caller.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?

        app_service_identity_errors(db, role_ref, resulting["grants"]?, caller, caller_level)
      end

      # Public: the app service-identity authority gate, reused by the key
      # issuance path (`App::ApiKeys.issue`) so a key is never issued for a
      # service identity the issuing caller could not have minted. `system`,
      # `preview`, and app-scoped callers skip (the route gates the operator
      # channel; an app-scoped caller's role is the pinned role itself).
      def self.authorize_app_service_identity(
        db : DB::Connection,
        role_ref : String,
        grants : JSON::Any?,
        auth_context : AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.system?
        return nil if auth_context.preview?
        return nil if auth_context.app_scoped?
        principal = auth_context.principal
        return denial(["elected role carries no usable authority level"]) unless principal.is_a?(Principal::Real)
        caller = principal.active_role
        caller_level = caller.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?

        app_service_identity_errors(db, role_ref, grants, caller, caller_level)
      end

      # Public: the pinned-role authority gate for operator key issuance
      # (`IAM::ServiceAccounts.issue_key`). The caller may pin a service
      # account key to a role only when the pinned role sits at or below the
      # caller level and every permission line of the pinned role is implied
      # by the caller's active role. `system` and `preview` contexts skip
      # (the route refuses them anyway). Returns `nil` when the caller may
      # pin the role, else the `403` denial.
      def self.authorize_pinned_role(
        db : DB::Connection,
        role_ref : String,
        auth_context : AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.system?
        return nil if auth_context.preview?

        principal = auth_context.principal
        return denial(["elected role carries no usable authority level"]) unless principal.is_a?(Principal::Real)
        caller = principal.active_role
        caller_level = caller.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?

        unless role_ref.starts_with?("iam.Roles.")
          return denial(["pinned role '#{role_ref}' is not a qualified role reference (iam.Roles.{name})"])
        end

        role_content = IAM::Helpers.find_role_content(db, role_ref)
        if role_content.nil?
          return denial(["pinned role '#{role_ref}' does not exist, is deleted, or carries no usable level"])
        end

        pinned = begin
          ActiveRole.from_projection_content(role_content)
        rescue ex : ArgumentError
          return denial(["pinned role '#{role_ref}' is not a usable role document (#{ex.message})"])
        end

        details = [] of String
        level = pinned.level
        if level.nil?
          details << "pinned role '#{role_ref}' does not exist, is deleted, or carries no usable level"
        elsif level > caller_level
          details << "pinned role '#{role_ref}' (level #{level}) is above the caller level (#{caller_level})"
        end

        pinned.permissions.each_with_index do |line, index|
          next if caller.permissions.any? { |held| line.implied_by?(held) }
          details << "pinned role '#{role_ref}' permissions[#{index}] " \
                     "(#{line.action} on #{line.domain}.#{line.path.join(".")}) " \
                     "is not implied by the caller's role"
        end

        details.empty? ? nil : denial(details)
      end

      # The shared app service-identity check: the pinned role's level must
      # not exceed the caller level, and every grant line must be implied by
      # the caller's role. Returns `nil` when the caller may mint the
      # identity, else the `403` denial.
      private def self.app_service_identity_errors(
        db : DB::Connection,
        role_ref : String,
        grants : JSON::Any?,
        caller : ActiveRole,
        caller_level : Int32,
      ) : Facet::ServiceError?
        details = [] of String

        level = role_level(db, role_ref)
        if level.nil?
          details << "service role '#{role_ref}' does not exist, is deleted, or carries no usable level"
        elsif level > caller_level
          details << "service role '#{role_ref}' (level #{level}) is above the caller level (#{caller_level})"
        end

        details.concat(grant_authority_errors(grants, caller))

        details.empty? ? nil : denial(details)
      end

      # Every grant action must be implied by the caller's role — the service
      # identity's reach is `grant ∩ role`, so a grant beyond the caller's own
      # authority would widen the app key past the caller. Malformed entries
      # and wildcard targets are skipped: `App::GrantsAuthoring` owns their
      # refusal (the boundary runs before it).
      private def self.grant_authority_errors(grants : JSON::Any?, caller : ActiveRole) : Array(String)
        return [] of String if grants.nil?
        entries = grants.as_a?
        return [] of String unless entries

        errors = [] of String
        entries.each_with_index do |entry, index|
          grant = parse_grant(entry)
          next if grant.nil? || grant.wildcard_target?

          grant.actions.each do |action|
            line = Permission.new(action: action.name, domain: grant.domain, path: grant.path)
            unless caller.permissions.any? { |held| line.implied_by?(held) }
              errors << "grants[#{index}] action '#{action.name}' on #{grant.target} is not implied by the caller's role"
            end
          end
        end
        errors
      end

      # Parses one grant entry, or `nil` when it is malformed — the authoring
      # gate (`App::GrantsAuthoring`) owns the shape refusal.
      private def self.parse_grant(entry : JSON::Any) : Grant?
        Grant.from_json(entry)
      rescue ArgumentError
        nil
      end

      # ── iam.Account ─────────────────────────────────────────────────────

      private def self.authorize_account(
        db : DB::Connection,
        operation : String,
        previous : JSON::Any?,
        resulting : JSON::Any?,
        caller_level : Int32,
      ) : Facet::ServiceError?
        # Target protection: an account whose current ceiling is above the
        # caller level is read-only to that caller — update, action, and
        # delete all refuse, including cosmetic edits. This closes the
        # `admin.level 100 → 30` attack before the assignment checks run.
        if previous && operation != "create"
          ceiling = account_ceiling(db, previous)
          return ceiling if ceiling.is_a?(Facet::ServiceError)
          if (c = ceiling.as(Int32)) && c > caller_level
            return denial(["account's current role ceiling (#{c}) is above the caller level (#{caller_level})"])
          end
        end

        return nil if resulting.nil?

        # Assignment checks run against the final content: every role in
        # the final array must exist, be live, and sit at or below the
        # caller level.
        role_refs = string_array(resulting, "roles")
        details = [] of String
        role_refs.each do |ref|
          level = role_level(db, ref)
          if level.nil?
            details << "role '#{ref}' does not exist, is deleted, or carries no usable level"
          elsif level > caller_level
            details << "role '#{ref}' (level #{level}) is above the caller level (#{caller_level})"
          end
        end

        default_role = default_role_ref(resulting)
        if default_role
          unless role_refs.includes?(default_role)
            details << "default_role '#{default_role}' is not a member of the final roles array"
          end
        end

        details.empty? ? nil : denial(details)
      end

      # Public target-account authority gate for operator routes that act on
      # another account's credentials (temporary password, invite, credential
      # states): the target account's current role ceiling must not exceed
      # the caller level. System callers skip; a caller without a usable
      # level fails closed. A missing target account returns nil — the
      # service answers its own 422.
      def self.target_account_ceiling_denial(
        db : DB::Connection,
        target_account_id : String,
        auth_context : AuthContext,
      ) : Facet::ServiceError?
        return nil if auth_context.system?
        principal = auth_context.principal
        return denial(["elected role carries no usable authority level"]) unless principal.is_a?(Principal::Real)
        caller_level = principal.active_role.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?

        role_refs = AccountLoader.load_role_ids(db, target_account_id)
        return nil if role_refs.nil?
        ceiling = roles_ceiling(db, role_refs)
        return ceiling if ceiling.is_a?(Facet::ServiceError)
        if (c = ceiling.as(Int32)) > caller_level
          return denial(["account's current role ceiling (#{c}) is above the caller level (#{caller_level})"])
        end
        nil
      end

      # The highest level among an account's currently assigned roles.
      # Unresolvable role content (missing, deleted, or level-less) denies —
      # fail closed, System repairs.
      private def self.account_ceiling(db : DB::Connection, content : JSON::Any) : Int32 | Facet::ServiceError
        roles_ceiling(db, string_array(content, "roles"))
      end

      # Highest level across one role reference list. Unresolvable role
      # content (missing, deleted, or level-less) denies — fail closed.
      private def self.roles_ceiling(db : DB::Connection, role_refs : Array(String)) : Int32 | Facet::ServiceError
        ceiling = 0
        role_refs.each do |ref|
          level = role_level(db, ref)
          return denial(["assigned role '#{ref}' does not exist, is deleted, or carries no usable level"]) if level.nil?
          ceiling = level if level > ceiling
        end
        ceiling
      end

      # ── iam.RoleTemplate ────────────────────────────────────────────────

      # The ceiling gate for the template impact dry-run (`POST
      # /Api/iam/RoleTemplate/:name/impact`): the same ceiling the save
      # applies, so the preview never shows content the caller could not
      # write and cannot end in a save the ceiling refuses. `system` and
      # `preview` contexts skip the gate exactly as `authorize_transition`
      # does; a principal without a usable level fails closed.
      def self.impact_denial(db : DB::Connection, template_name : String, auth_context : AuthContext) : Facet::ServiceError?
        return nil if auth_context.system?
        return nil if auth_context.preview?
        principal = auth_context.principal
        return denial(["elected role carries no usable authority level"]) unless principal.is_a?(Principal::Real)
        caller_level = principal.active_role.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?
        template_ceiling_denial(db, template_name, caller_level)
      end

      # A template write is allowed iff the caller could have made each
      # resulting role write by hand: every template line must be implied
      # by a caller line, and the template's tags must be contained by the
      # caller's. The template's ceiling — the highest level among the
      # composed roles that reference it — gates the write too: a caller
      # below the ceiling cannot edit the template, because the edit would
      # widen a role above the caller.
      private def self.authorize_role_template(
        db : DB::Connection,
        operation : String,
        previous : JSON::Any?,
        resulting : JSON::Any?,
        caller : ActiveRole,
        caller_level : Int32,
      ) : Facet::ServiceError?
        # Target protection: the template's ceiling is the highest level
        # among the composed roles that reference it.
        if previous && operation != "create"
          name = previous["name"]?.try(&.as_s?)
          return template_ceiling_denial(db, name, caller_level) if name
        end

        return nil if resulting.nil?
        return nil if operation == "delete"

        details = [] of String

        baselines = [caller]
        baselines << ActiveRole.from_projection_content(previous) if previous && operation != "create"

        details.concat(permission_line_errors(resulting, baselines))
        details.concat(tag_errors(previous, resulting, caller))

        details.empty? ? nil : denial(details)
      end

      # The ceiling gate shared by the template save and its impact
      # dry-run: denies when the template's ceiling — the highest level
      # among the composed roles that reference it — exceeds the caller
      # level. Returns `nil` when the caller may proceed.
      private def self.template_ceiling_denial(db : DB::Connection, template_name : String, caller_level : Int32) : Facet::ServiceError?
        ceiling = template_ceiling(db, template_name)
        return ceiling if ceiling.is_a?(Facet::ServiceError)
        if (c = ceiling.as(Int32)) > caller_level
          return denial(["template is referenced by a role at level #{c}, above the caller level (#{caller_level})"])
        end
        nil
      end

      # The highest level among the live roles whose `template_refs`
      # contains the template. Zero when no role references it. A
      # referencing role with no usable level denies — fail closed. A ref
      # is stored verbatim as the client sent it — the bare name (the UI
      # and the composed-role save) or the qualified document id — and
      # both forms match here; template names carry no dots, so the two
      # cannot collide.
      private def self.template_ceiling(db : DB::Connection, template_name : String) : Int32 | Facet::ServiceError
        ref = "iam.RoleTemplate.#{template_name}"
        rows = db.query_all(
          "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Roles' AND deleted_at IS NULL",
          as: JSON::Any,
        )
        ceiling = 0
        rows.each do |content|
          refs = content["template_refs"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          next unless refs.includes?(template_name) || refs.includes?(ref)
          level = content_level(content)
          return denial(["referencing role carries no usable level"]) if level.nil?
          level = TOP_LEVEL if anonymous_role?(content)
          ceiling = level if level > ceiling
        end
        ceiling
      end

      # ── iam.Roles ───────────────────────────────────────────────────────

      # Public gate for preflight paths that write `iam.Roles` under the
      # System actor on a Real caller's behalf (portable import, package
      # install): the caller must be at the top authority level to create,
      # update, or delete the anonymous role. Returns `nil` when the caller
      # may proceed, a `403` denial otherwise. System, Preview, and headless
      # (`nil`) callers stay outside this gate.
      def self.anonymous_write_denial(auth_context : AuthContext?) : Facet::ServiceError?
        return nil if auth_context.nil?
        return nil if auth_context.system?
        return nil if auth_context.preview?
        principal = auth_context.principal
        return nil unless principal.is_a?(Principal::Real)
        caller_level = principal.active_role.level
        return denial(["elected role carries no usable authority level"]) if caller_level.nil?
        anonymous_level_denial(caller_level)
      end

      private def self.anonymous_level_denial(caller_level : Int32) : Facet::ServiceError?
        return nil if caller_level >= TOP_LEVEL
        denial(["the anonymous role can only be written by a caller at level #{TOP_LEVEL} (caller level: #{caller_level})"])
      end

      private def self.anonymous_role?(content : JSON::Any?) : Bool
        IAM.anonymous_role_content?(content)
      end

      # The anonymous-role write gate: the role is held by every
      # credential-less request and every roleless account, so it stays above
      # any caller below the top authority level. The check covers previous
      # and resulting content: update, action, and delete carry the role in
      # `previous`; create (including re-create after delete) carries it in
      # `resulting`.
      private def self.anonymous_role_denial(previous : JSON::Any?, resulting : JSON::Any?, caller_level : Int32) : Facet::ServiceError?
        return nil unless anonymous_role?(previous) || anonymous_role?(resulting)
        anonymous_level_denial(caller_level)
      end

      # Target protection: the current role level gates update, action, and
      # delete before any power comparison — a narrowing-only PATCH of a
      # higher role is still a write to a stronger authority.
      private def self.target_protection_denial(operation : String, previous : JSON::Any?, caller_level : Int32) : Facet::ServiceError?
        return nil unless previous && operation != "create"
        prev_level = content_level(previous)
        return denial(["existing role carries no usable level"]) if prev_level.nil?
        return denial(["existing role level (#{prev_level}) is above the caller level (#{caller_level})"]) if prev_level > caller_level
        nil
      end

      private def self.authorize_roles(
        db : DB::Connection,
        operation : String,
        previous : JSON::Any?,
        resulting : JSON::Any?,
        caller : ActiveRole,
        caller_level : Int32,
        escapes : Array(ActiveRole),
      ) : Facet::ServiceError?
        if err = anonymous_role_denial(previous, resulting, caller_level)
          return err
        end

        if err = target_protection_denial(operation, previous, caller_level)
          return err
        end

        return nil if resulting.nil?

        if operation == "delete"
          return nil
        end

        details = [] of String

        # Explicit resulting level, against the caller level.
        new_level = content_level(resulting)
        if new_level.nil?
          details << "resulting role carries no usable level"
        elsif new_level > caller_level
          details << "resulting level (#{new_level}) is above the caller level (#{caller_level})"
        end

        # Unrecognized role-power fields. `name` and `description` are safe
        # metadata; everything else outside the known set denies when the
        # write adds or changes it.
        unknown_field_errors(previous, resulting).each { |d| details << d }

        # Power containment: the resulting role must stay inside the union
        # of the previous role's power (on update/action) and the caller's
        # own power. On create there is no previous baseline.
        baselines = [caller]
        if previous && operation != "create"
          baselines << ActiveRole.from_projection_content(previous)
        end

        details.concat(permission_line_errors(resulting, baselines))
        details.concat(tag_errors(previous, resulting, caller))
        details.concat(assistant_power_errors(previous, resulting, baselines, escapes, caller))

        details.empty? ? nil : denial(details)
      end

      # Every resulting permission line must be implied by one baseline line
      # (previous or caller). Line-level details name the offending index.
      private def self.permission_line_errors(resulting : JSON::Any, baselines : Array(ActiveRole)) : Array(String)
        lines = resulting["permissions"]?.try(&.as_a?) || [] of JSON::Any
        errors = [] of String
        lines.each_with_index do |raw, idx|
          line = begin
            Permission.from_json(raw)
          rescue ex : ArgumentError
            errors << "permissions[#{idx}] is not a valid permission line (#{ex.message})"
            next
          end
          unless baselines.any? { |b| b.permissions.any? { |p| line.implied_by?(p) } }
            errors << "permissions[#{idx}] (#{line.action} on #{line.domain}.#{line.path.join(".")}) is not implied by the previous role or the caller's role"
          end
        end
        errors
      end

      # New visible tags must be contained by the union of the previous and
      # caller tags, per entry. A resulting `(key, tag)` is covered when a
      # baseline entry whose key matches the resulting key (prefix-match,
      # like `on`) carries the tag — a caller entry on `*.*` or `crm.*`
      # covers `crm.Deal`. The wildcard tag contains everything.
      private def self.tag_errors(previous : JSON::Any?, resulting : JSON::Any?, caller : ActiveRole) : Array(String)
        resulting_tags = visible_tags_of(resulting)
        return [] of String if resulting_tags.entries.empty?

        baselines = [caller.visible_tags]
        baselines << visible_tags_of(previous) if previous

        errors = [] of String
        resulting_tags.entries.each do |key, tags|
          tags.each do |tag|
            next if baseline_covers_tag?(baselines, key, tag)
            errors << "visible_tags['#{key}'] tag '#{tag}' exceeds the previous and caller tag union"
          end
        end
        errors
      end

      # True when some baseline entry carries `tag` (or the wildcard tag,
      # which contains everything) and its key matches the resulting key
      # (prefix-match, like `on`).
      private def self.baseline_covers_tag?(baselines : Array(VisibleTags), key : String, tag : String) : Bool
        parts = key.split('.')
        return false if parts.size < 2
        domain = parts[0]
        path = parts[1..]

        baselines.any? do |baseline|
          baseline.entries.any? do |bkey, btags|
            next false unless VisibleTags.key_matches?(bkey, domain, path)
            btags.includes?(tag) || btags.includes?(VisibleTags::WILDCARD_TAG)
          end
        end
      end

      # The assistant power pair is one value: the resulting pair must be
      # implied by ONE baseline, never assembled from two. Disabled access is
      # the narrowest state; unlimited budget is broader than every numeric
      # budget. The assistant channel rides the `connectivity` list — the same
      # containment covers a widening from `[]` to a channel-carrying list.
      #
      # Access containment always reads the caller's own role (plus the
      # caller's other roles): enabling the channel on your own role is a
      # widening, not a restore.
      #
      # Budget containment drops the target row from the baselines when the
      # caller edits its own active role (`self_edit?`). The role is its own
      # ceiling, so keeping it makes the budget a one-way ratchet — a lowered
      # budget can never be raised or cleared (F08-02). The budget is then
      # bounded by the caller's OTHER roles (`escapes`, see
      # `assistant_escapes`); a caller holding no other role is unbounded, so
      # the sole-admin lockout has an API recovery path. The account-wide
      # effective budget is the maximum over every held enabling role, so a
      # restore at or below one of them cannot raise what the account may
      # spend.
      private def self.assistant_power_errors(previous : JSON::Any?, resulting : JSON::Any?, baselines : Array(ActiveRole), escapes : Array(ActiveRole), caller : ActiveRole) : Array(String)
        enabled = connectivity_contains?(resulting, "assistant")
        budget = resulting.try(&.["assistant_token_budget"]?).try(&.as_i64?)

        # Access containment: enabling the channel must be implied by a
        # baseline (the caller's own role or another held role).
        if enabled && !(baselines + escapes).any?(&.channel?("assistant"))
          return ["assistant access exceeds every enabling baseline (previous role and caller role)"]
        end

        # Budget containment. A self-edit excludes the target row: the budget
        # is bounded by the caller's other roles, and unbounded when the
        # caller holds none.
        budget_baselines = self_edit?(previous, caller) ? escapes : baselines
        return [] of String if budget_baselines.empty?
        return [] of String if budget_baselines.any? { |b| assistant_power_implied_by?(enabled, budget, b) }

        if enabled
          ["assistant access or budget exceeds every enabling baseline (previous role and caller role)"]
        else
          # Disabled access is implied by every baseline; reaching here
          # means the budget alone widened past all of them.
          ["assistant token budget exceeds every baseline (previous role and caller role)"]
        end
      end

      private def self.assistant_power_implied_by?(enabled : Bool, budget : Int64?, baseline : ActiveRole) : Bool
        return true unless enabled
        return false unless baseline.channel?("assistant")

        baseline_budget = baseline.assistant_token_budget
        return true if baseline_budget.nil?
        return false if budget.nil?
        budget <= baseline_budget
      end

      # True when the write targets the caller's own active role — the shape
      # where the previous role content and the caller role are the same
      # baseline. `caller.role_id` carries the bare role name; the stored
      # role's `name` field is the same string (role names are immutable).
      private def self.self_edit?(previous : JSON::Any?, caller : ActiveRole) : Bool
        return false if previous.nil?
        previous["name"]?.try(&.as_s?) == caller.role_id
      end

      # The caller's other roles — the budget baseline when the caller edits
      # its own active role (B-372 / F08-02).
      #
      # The guard's baselines are the caller's elected role and the previous
      # role content. When both are the same role — the caller writes their
      # own active role — the lowered budget becomes its own baseline, and a
      # raise or clear is refused even though nothing else constrains it.
      # The lock is then one-way: rolling usage past the lowered budget
      # answers `429` on every assistant turn (`Assistant::Limits`), and no
      # role write can lift it.
      #
      # This returns the caller's *other* roles (the account's remaining
      # roles, read from the account projection) and is empty in every other
      # case. `assistant_power_errors` uses them as the budget baseline for a
      # self-edit, so a raise or clear is bounded by the widest other
      # enabling role — `nil` (unlimited) when any of them is unlimited,
      # otherwise their maximum budget, the same value
      # `Assistant::Access.effective_budget` already enforces account-wide.
      # A caller holding no other role is unbounded: the sole-admin lockout
      # has an API recovery path. The `iam.Roles` write permission is still
      # required, and the caller level and target-protection rules still
      # apply.
      private def self.assistant_escapes(
        db : DB::Connection,
        auth_context : AuthContext,
        caller : ActiveRole,
        previous : JSON::Any?,
        resulting : JSON::Any?,
      ) : Array(ActiveRole)
        return [] of ActiveRole if previous.nil? || resulting.nil?
        return [] of ActiveRole unless self_edit?(previous, caller)
        return [] of ActiveRole if auth_context.can?("update", "iam", ["Roles"]).is_a?(CanResult::Denied)

        role_ids = AccountLoader.load_role_ids(db, auth_context.account_id) || return [] of ActiveRole
        role_ids.compact_map do |role_id|
          next if role_id == caller.stored_role_id
          content = IAM::RoleStore.fetch(db, role_id)
          content.try { |c| ActiveRole.from_projection_content(c) }
        end
      end

      # True when the content's `connectivity` array names the channel. A
      # missing or malformed array reads as empty.
      private def self.connectivity_contains?(content : JSON::Any?, channel : String) : Bool
        return false if content.nil?
        channels = content["connectivity"]?.try(&.as_a?) || return false
        channels.any?(&.as_s?.try(&.==(channel)))
      end

      # A Real write that adds or changes an unrecognized role field is
      # denied until `RoleAuthority` learns its power semantics. Unchanged
      # pre-existing fields pass (System wrote them, or history carries
      # them) — the rule gates this write, not the stored shape.
      private def self.unknown_field_errors(previous : JSON::Any?, resulting : JSON::Any?) : Array(String)
        result_h = resulting.as_h?
        return [] of String if result_h.nil?

        errors = [] of String
        result_h.each_key do |key|
          next if KNOWN_ROLE_FIELDS.includes?(key)
          next if SAFE_ROLE_FIELDS.includes?(key)

          if previous.nil?
            errors << "'#{key}' is not a recognized role field"
          else
            prev_h = previous.as_h?
            if prev_h.nil? || prev_h[key]? != result_h[key]
              errors << "'#{key}' is not a recognized role field and this write changes it"
            end
          end
        end
        errors
      end

      # ── Shared lookups ──────────────────────────────────────────────────

      private def self.authority_target?(domain : String, doc_type : String) : Bool
        {domain, doc_type} == {"iam", "Account"} ||
          {domain, doc_type} == {"iam", "Roles"} ||
          {domain, doc_type} == {"iam", "RoleTemplate"} ||
          {domain, doc_type} == {"app", "App"}
      end

      # Resolves one role reference to its level through the shared role
      # content cache (`IAM::RoleStore` — the same reader every role load
      # uses). `nil` — missing, deleted, or level-less — denies.
      private def self.role_level(db : DB::Connection, role_ref : String) : Int32?
        content = IAM::RoleStore.fetch(db, role_ref)
        return nil if content.nil?
        content_level(content)
      end

      private def self.content_level(content : JSON::Any) : Int32?
        content.as_h?.try(&.["level"]?).try(&.as_i64?).try(&.to_i32)
      end

      private def self.string_array(content : JSON::Any, key : String) : Array(String)
        content.as_h?.try(&.[key]?).try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      end

      private def self.default_role_ref(content : JSON::Any) : String?
        raw = content.as_h?.try(&.["default_role"]?)
        return nil if raw.nil? || raw.raw.nil?
        raw.as_s?
      end

      private def self.visible_tags_of(content : JSON::Any?) : VisibleTags
        return VisibleTags.default if content.nil?
        VisibleTags.from_json(content.as_h?.try(&.["visible_tags"]?))
      end

      private def self.denial(details : Array(String)) : Facet::ServiceError
        Facet::ServiceError.new(
          403,
          "Role authority refused this write",
          details: details.map { |d| ValidationError.new(d, code: "forbidden") },
        )
      end
    end
  end
end
