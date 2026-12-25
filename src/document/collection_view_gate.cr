# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "pg"
require "../database"
require "../doctype/doctype_definition"
require "../doctype/definition_store"
require "../doctype/collection_view_title_template"
require "../util/filter_set"
require "./filter_compiler"
require "../validation_error"

module Facet
  module Document
    # Write-time semantic gate for the `core.CollectionView` `config` field.
    #
    # `config` is a free-form `object` at the document layer — the definition
    # declares no properties, so the generic schema validation accepts any
    # nested shape. The per-surface rules live in the frontend editor
    # (`frontend/src/lib/collectionView/config.ts`, `validateDraft`) and in
    # the renderer's tolerant fallbacks, so a config the renderer cannot use
    # used to land with a `201` and then render an empty surface. This gate
    # runs those rules against the **parent** doctype's definition at the
    # document write doors and answers `422` with field paths, mirroring
    # `Document::ViewTemplateGate` for `core.DocumentView`.
    #
    # The rules, per `surface`:
    #
    # | Surface    | Rule |
    # |------------|------|
    # | `table`    | at least one column; every column `key` is declared on the parent doctype (or is a system timestamp, or the `parent_id` system column on an owned child) |
    # | `calendar` | `discriminator` exists and serves the window filter (`gte` + `lte`, or a `period` / `dateperiod` range type) |
    # | `kanban`   | `mode ∈ {values, custom}`; `values` needs a `group_by` that exists, is writable, is `enum` / `boolean`, and serves `eq`; `custom` needs at least one lane |
    # | `grid`     | the table's column rules; a `summary` is a known aggregate on an aggregate-able field; `editable: true` only on a writable field; `grid.frozen` is an integer in `0..columns.length`; `grid.filters` keys serve their operators; `grid.sort` entries are known, sortable fields |
    #
    # The field rules mirror the frontend pickers (`discriminatorFields`,
    # `groupableFields`), which read the derived operator set — the same set
    # `FieldDefinition#operators` exposes here.
    #
    # ## Stale keys
    #
    # A stored config outlives the fields it names: a republished doctype
    # drops a field the view still columns, and the renderer then shows a
    # dead column that no longer renders. Such a key is **stale**, not
    # invalid. On an **update**, the write door runs `prune` over the
    # submitted config before `validate`, so a save drops the stale entry
    # instead of answering `422 unknown_field` and trapping the user in a
    # view they cannot save. Publish runs the same `prune` to converge the
    # live views to the republished shape.
    #
    # On a **create** there is no prior state: every key the caller submits
    # is an author decision, so an unknown key is refused with `422
    # unknown_field` (`create_errors`) — a `201` that silently discarded
    # input is the wrong answer at the authoring door.
    #
    # Staleness means the field is **unknown**. A declared field that cannot
    # serve the surface — a calendar `discriminator` without the window
    # operators, a kanban `group_by` without `equality` — is an author
    # mistake: prune keeps it and `validate` answers with the field name and
    # the capability it lacks.
    module CollectionViewGate
      # Calendar discriminator types — the range types fetch their window
      # with no field filter (native range), the others need `gte` + `lte`.
      CALENDAR_DISCRIMINATOR_TYPES = Set{"date", "datetime", "period", "dateperiod"}

      # Kanban group-by types — one lane per declared enum value, or the
      # True / False pair for a boolean.
      KANBAN_GROUP_BY_TYPES = Set{"enum", "boolean"}

      # System-managed timestamp columns. Every projection row carries them,
      # and the view editor offers them as table columns and calendar
      # discriminators, so the gate resolves them beside the declared fields.
      SYSTEM_TIMESTAMP_FIELDS = Set{"created_at", "updated_at"}

      # System-managed actor columns (`projections.created_by` /
      # `last_updated_by`). They render as columns and serve text filters,
      # but — being free-text ids — they are neither sortable nor calendar
      # discriminators.
      SYSTEM_ACTOR_FIELDS = Set{"created_by", "last_updated_by"}

      # Operators the system actor columns serve as filters — the compiler's
      # `ACTOR_OPERATORS` family (`Document::FilterCompiler.allowed_operators`).
      GRID_ACTOR_FILTER_OPERATORS = Set{"eq", "ne", "match", "in"}

      # The system-managed parent-link column (`meta.parent_id`) an owned
      # child's listing may carry. The key mirrors the reserved
      # `parent_id__eq` filter field (`Document::List::PARENT_FILTER_KEY`).
      PARENT_COLUMN_KEY = "parent_id"

      # Kanban lane modes.
      KANBAN_MODES = Set{"values", "custom"}

      # Grid Σ aggregates — `count` runs field-free on any column; the field
      # aggregates need an aggregate-able numeric type, mirroring
      # `List::Aggregate.AGGREGATE_FIELD_TYPES` (the backend answers 422 for
      # anything else at read time).
      GRID_SUMMARIES       = Set{"count", "sum", "avg", "min", "max"}
      GRID_AGGREGATE_TYPES = Set{"integer", "duration", "money"}

      # Grid column editability — the field types the cell editors cover,
      # mirroring the frontend `WRITABLE_FIELD_TYPES` (`grid/fieldTypes.ts`).
      # Containers, `data`, `file`, `secret`, and `any` never edit in the grid.
      GRID_WRITABLE_FIELD_TYPES = Set{"string", "longtext", "integer", "money", "date",
                                      "datetime", "period", "dateperiod", "enum", "boolean", "reference", "color",
                                      "duration", "phone", "url"}

      # Grid sort — the field types a list sort serves, mirroring
      # `Document::List.sort_expression_for` (the frontend
      # `SORTABLE_FIELD_TYPES`). Anything else answers `422 unsortable_field`
      # at read time.
      GRID_SORTABLE_FIELD_TYPES = Set{"string", "longtext", "integer", "boolean", "enum",
                                      "money", "datetime", "date", "reference", "color", "duration", "phone", "url"}

      # Operators the system timestamp columns serve as filters — the
      # compiler's `TIMESTAMP_OPERATORS` family
      # (`Document::FilterCompiler.allowed_operators`).
      GRID_TIMESTAMP_FILTER_OPERATORS = Set{"eq", "ne", "gt", "gte", "lt", "lte", "between"}

      # Validates a `core.CollectionView` content object's `config` against
      # the parent doctype definition (the `core.DocType` projection the
      # view attaches to). `surface` is the view's surface — `config` alone
      # does not carry it; `errors` reads it from the document and the
      # update door passes the submitted one (the patch's, else the stored
      # one). Returns one `ValidationError` per problem, empty when there is
      # nothing to check: no `config`, no resolvable `surface`, no parent
      # id, or an unresolvable parent definition.
      #
      # Shared by the create and update dispatches, and by
      # `Doctype::Check` for the post-hoc diagnostics pass.
      def self.errors(
        db : DB::Connection,
        parent_id : String?,
        document : JSON::Any,
      ) : Array(ValidationError)
        errors(db, parent_id, document["config"]?, document["surface"]?.try(&.as_s?))
      end

      # The config-and-surface form of `errors`: resolves the parent
      # definition, then runs the pure rule set (`validate`). Empty when
      # there is no `config`, no `surface`, no parent id, or the parent
      # definition cannot be resolved.
      def self.errors(
        db : DB::Connection,
        parent_id : String?,
        config : JSON::Any?,
        surface : String?,
      ) : Array(ValidationError)
        return [] of ValidationError unless config
        return [] of ValidationError unless surface
        return [] of ValidationError unless parent_id

        case defn = Doctype::DefinitionStore.fetch!(db, parent_id)
        when Doctype::DoctypeDefinition
          errors = validate(config, surface, defn)
          errors + unknown_key_errors(config, surface, defn)
        else
          [] of ValidationError
        end
      end

      # Extracts the calendar title template from a `core.CollectionView`
      # `config` value and validates it against the parent doctype's
      # definition. Returns an empty array when there is nothing to check (no
      # calendar config or no template) or when the parent definition cannot
      # be resolved.
      def self.title_template_errors(
        db : DB::Connection,
        parent_id : String?,
        config : JSON::Any?,
      ) : Array(ValidationError)
        return [] of ValidationError unless parent_id

        template = config.try(&.dig?("calendar", "title_template")).try(&.as_s?)
        return [] of ValidationError unless template

        case defn = Doctype::DefinitionStore.fetch!(db, parent_id)
        when Doctype::DoctypeDefinition
          Doctype::CollectionView::TitleTemplate.validate(template, defn)
        else
          [] of ValidationError
        end
      end

      # The stale entries a `prune` would drop from `config` — the update
      # door reports them so a save that discarded input stays visible
      # instead of silent. `parent_definition` is the parent doctype
      # definition the caller already resolved.
      def self.stale_errors(
        config : JSON::Any,
        surface : String?,
        parent_definition : Doctype::DoctypeDefinition,
      ) : Array(ValidationError)
        return [] of ValidationError unless surface
        unknown_key_errors(config, surface, parent_definition)
      end

      # The create-door form of `errors`: validates the caller's `config`
      # as submitted, then reports every entry the stale-key `prune` would
      # drop as `422 unknown_field`. A create has no prior state, so an
      # unknown key is a caller mistake, not staleness — the door refuses
      # it instead of answering `201` with the entry silently removed.
      #
      # An update keeps the prune-and-validate flow (`errors`): a stored
      # key that went stale after a republish must not trap the save.
      def self.create_errors(
        db : DB::Connection,
        parent_id : String?,
        document : JSON::Any,
      ) : Array(ValidationError)
        create_errors(db, parent_id, document["config"]?, document["surface"]?.try(&.as_s?))
      end

      # The config-and-surface form of `create_errors`.
      def self.create_errors(
        db : DB::Connection,
        parent_id : String?,
        config : JSON::Any?,
        surface : String?,
      ) : Array(ValidationError)
        return [] of ValidationError unless config
        return [] of ValidationError unless surface
        return [] of ValidationError unless parent_id

        case defn = Doctype::DefinitionStore.fetch!(db, parent_id)
        when Doctype::DoctypeDefinition
          errors = validate(config, surface, defn)
          errors + unknown_key_errors(config, surface, defn)
        else
          [] of ValidationError
        end
      end

      # The pure rule set: validates `config` against `surface` and the
      # parent doctype definition. No database access — `errors` resolves
      # the parent and delegates here.
      def self.validate(
        config : JSON::Any,
        surface : String?,
        parent_definition : Doctype::DoctypeDefinition,
      ) : Array(ValidationError)
        errors = [] of ValidationError
        case surface
        when "table"
          validate_table(config, parent_definition, errors)
        when "grid"
          validate_grid(config, parent_definition, errors)
        when "calendar"
          validate_calendar(config, parent_definition, errors)
        when "kanban"
          validate_kanban(config, parent_definition, errors)
        end
        errors
      end

      # Drops the stale references from a `core.CollectionView` config —
      # every column whose key the parent doctype no longer declares, every
      # `grid.sort` entry that names one, a calendar `discriminator` or
      # kanban `group_by` that names a field the definition no longer
      # declares, and every `grid.filters` entry that names one. Returns
      # `nil` when the config carries nothing stale.
      #
      # A republished doctype drops fields a live view still names; the
      # stale entry is not invalid, it is outdated. `prune` lets a save drop
      # it instead of answering `422 unknown_field`, and lets publish
      # converge the live views to the new shape.
      #
      # Staleness is an **unknown field** only. A field the definition still
      # declares but that cannot serve the surface (an enum without
      # `equality`, a string `discriminator`) is an author mistake, not a
      # stale key: prune leaves it in place so `validate` answers with the
      # field name and the capability it lacks instead of the required-field
      # sentence (F10-01).
      #
      # Only the update door and publish call this; the create door refuses
      # unknown keys instead (see `create_errors`).
      def self.prune(
        db : DB::Connection,
        parent_id : String?,
        config : JSON::Any,
        surface : String?,
      ) : JSON::Any?
        return nil unless parent_id
        return nil unless surface

        case defn = Doctype::DefinitionStore.fetch!(db, parent_id)
        when Doctype::DoctypeDefinition
          prune(config, surface, defn)
        else
          nil
        end
      end

      # The pure prune rule set: `config` against `surface` and the parent
      # doctype definition. No database access — `prune` resolves the
      # parent and delegates here. Returns `nil` when the config carries no
      # stale reference (a value comparison, so a rebuilt-but-equal tree is
      # not reported as stale).
      def self.prune(
        config : JSON::Any,
        surface : String?,
        parent_definition : Doctype::DoctypeDefinition,
      ) : JSON::Any?
        return nil unless surface
        pruned = prune_config(config, surface, parent_definition)
        return nil unless pruned
        return nil if pruned == config
        pruned
      end

      private def self.validate_table(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        validate_columns(config, defn, errors, "table")
      end

      private def self.validate_grid(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        # The grid reuses the table's `config.columns` array, so the column
        # rules are the table's.
        validate_columns(config, defn, errors, "grid")

        columns = config["columns"]?.try(&.as_a?)
        return if columns.nil? || columns.empty? # fallback / empty — nothing to walk

        columns.each_with_index do |column, index|
          validate_grid_column(column, defn, index, errors)
        end

        grid = config["grid"]?
        validate_grid_settings(grid, columns.size, defn, errors) if grid
      end

      # The shared column walk: every `key` names a declared parent field or
      # a system timestamp. Shared by the table and the grid — the grid keeps
      # the table's columns on a surface switch.
      #
      # A config with no `columns` at all passes here: the renderer's fallback
      # lists the doctype's fields, and this is the state the stale-key prune
      # leaves when every saved column named a dropped field
      # (`CollectionViewGate.prune`). A present-but-empty array is refused —
      # it renders an empty table. A repeated key is refused too: the table
      # and grid key their columns by `key` (`each_key_duplicate`).
      private def self.validate_columns(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
        surface : String,
      ) : Nil
        columns = config["columns"]?.try(&.as_a?)
        return if columns.nil?
        if columns.empty?
          errors << ValidationError.new(
            field: "config.columns",
            message: "a #{surface} view needs at least one column",
            code: "required",
          )
          return
        end

        seen_keys = Set(String).new
        columns.each_with_index do |column, index|
          key = column["key"]?.try(&.as_s?)
          if key.nil? || key.empty?
            errors << ValidationError.new(
              field: "config.columns.#{index}.key",
              message: "column #{index + 1} has no key",
              code: "required",
            )
            next
          end
          unless seen_keys.add?(key)
            errors << ValidationError.new(
              field: "config.columns.#{index}.key",
              message: "duplicate column key '#{key}'",
              code: "duplicate_value",
            )
            next
          end
          next if field_known?(defn, key)
          errors << ValidationError.new(
            field: "config.columns.#{index}.key",
            message: "column '#{key}' is not a field of the parent doctype",
            code: "unknown_field",
          )
        end
      end

      private def self.validate_calendar(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        calendar = config["calendar"]?
        unless calendar
          errors << ValidationError.new(
            field: "config.calendar",
            message: "a calendar view needs a calendar configuration",
            code: "required",
          )
          return
        end

        discriminator = calendar["discriminator"]?.try(&.as_s?)
        if discriminator.nil? || discriminator.empty?
          errors << ValidationError.new(
            field: "config.calendar.discriminator",
            message: "a calendar view needs a discriminator field",
            code: "required",
          )
          return
        end

        unless serves_calendar_window?(defn, discriminator)
          errors << ValidationError.new(
            field: "config.calendar.discriminator",
            message: "discriminator '#{discriminator}' cannot serve the calendar window filter — it must be a date, datetime, period, or dateperiod field, and a date or datetime must serve the 'gte' and 'lte' filters (the 'comparison' capability)",
            code: "unsupported_field",
          )
        end
      end

      private def self.validate_kanban(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        kanban = config["kanban"]?
        unless kanban
          errors << ValidationError.new(
            field: "config.kanban",
            message: "a kanban view needs a kanban configuration",
            code: "required",
          )
          return
        end

        mode = kanban["mode"]?.try(&.as_s?)
        unless mode && KANBAN_MODES.includes?(mode)
          errors << ValidationError.new(
            field: "config.kanban.mode",
            message: "kanban mode must be 'values' or 'custom'",
            code: "invalid_value",
          )
          return
        end

        if mode == "values"
          validate_kanban_values(kanban, defn, errors)
        else
          validate_kanban_custom(kanban, errors)
        end
      end

      private def self.validate_kanban_values(
        kanban : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        group_by = kanban["group_by"]?.try(&.as_s?)
        if group_by.nil? || group_by.empty?
          errors << ValidationError.new(
            field: "config.kanban.group_by",
            message: "values mode needs a group-by field",
            code: "required",
          )
          return
        end

        unless groupable_field?(defn, group_by)
          errors << ValidationError.new(
            field: "config.kanban.group_by",
            message: "group-by '#{group_by}' cannot serve the lanes' equality filter — it must be a writable enum or boolean field that declares the 'equality' filter capability (declare filters on the field)",
            code: "unsupported_field",
          )
        end
      end

      private def self.validate_kanban_custom(
        kanban : JSON::Any,
        errors : Array(ValidationError),
      ) : Nil
        lanes = kanban["lanes"]?.try(&.as_a?)
        return if lanes && !lanes.empty?

        errors << ValidationError.new(
          field: "config.kanban.lanes",
          message: "custom mode needs at least one lane",
          code: "required",
        )
      end

      # The grid column semantics: a `summary` is a known aggregate — `count`
      # runs field-free, the others need an aggregate-able field type — and
      # `editable: true` is only valid on a writable field (the opt-out
      # `editable: false` is always fine). A key the parent doctype does not
      # declare is reported by `validate_columns`; the summary rule skips it.
      private def self.validate_grid_column(
        column : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        index : Int32,
        errors : Array(ValidationError),
      ) : Nil
        key = column["key"]?.try(&.as_s?)
        return if key.nil? || key.empty?

        summary = column["summary"]?.try(&.as_s?)
        if summary
          if GRID_SUMMARIES.includes?(summary)
            unless summary == "count"
              type_name = defn.fields[key]?.try(&.type.try(&.type_name))
              unless type_name && GRID_AGGREGATE_TYPES.includes?(type_name)
                shown = type_name || "of no declared type"
                errors << ValidationError.new(
                  field: "config.columns.#{index}.summary",
                  message: "summary '#{summary}' needs an integer, duration, or money field — column '#{key}' is #{shown}",
                  code: "unsupported_field",
                )
              end
            end
          else
            errors << ValidationError.new(
              field: "config.columns.#{index}.summary",
              message: "summary '#{summary}' is not a known aggregate (count, sum, avg, min, max)",
              code: "invalid_value",
            )
          end
        end

        return unless column["editable"]?.try(&.as_bool?) == true
        return if grid_writable_field?(defn, key)
        errors << ValidationError.new(
          field: "config.columns.#{index}.editable",
          message: "column '#{key}' cannot be editable in the grid — the field is computed, read_only, write_only, replicated, or of a type the cell editors do not cover",
          code: "unsupported_field",
        )
      end

      private def self.validate_grid_settings(
        grid : JSON::Any,
        column_count : Int32,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        if frozen = grid["frozen"]?
          count = frozen.as_i?
          if count.nil? || count < 0 || count > column_count
            errors << ValidationError.new(
              field: "config.grid.frozen",
              message: "grid.frozen must be an integer between 0 and the column count",
              code: "invalid_value",
            )
          end
        end

        if filters = grid["filters"]?.try(&.as_h?)
          filters.each do |key, value|
            unless grid_filter_serves?(defn, key)
              errors << ValidationError.new(
                field: "config.grid.filters.#{key}",
                message: "filter '#{key}' does not name a filterable target of the parent doctype with a served operator",
                code: "unsupported_field",
              )
              next
            end
            validate_grid_filter_value(key, value, defn, errors)
          end
        end

        if sort = grid["sort"]?.try(&.as_a?)
          sort.each_with_index do |entry, index|
            validate_grid_sort_entry(entry, defn, index, errors)
          end
        end
      end

      # The value-arity rule: the gate admits only a value shape the runtime
      # serves. An array value for a single-value operator (`__eq`, `__gt`,
      # …) passes the operator check but binds as the array's JSON string, so
      # the listing silently returns 0 rows (F10-N2). The shape vocabulary is
      # the compiler's own (`FilterCompiler.value_shape_for`), so the gate and
      # the runtime agree on which operators take an array.
      private def self.validate_grid_filter_value(
        key : String,
        value : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        shape = FilterCompiler.value_shape_for(defn, key)
        raw = value.raw
        ok = case shape
             when :array           then raw.is_a?(Array(JSON::Any))
             when :point_or_array  then raw.is_a?(Array(JSON::Any) | String)
             when :scalar_or_array then raw.is_a?(Array(JSON::Any) | String | Int64 | Float64 | Bool)
             else                       !raw.is_a?(Array(JSON::Any))
             end
        return if ok
        errors << ValidationError.new(
          field: "config.grid.filters.#{key}",
          message: "filter '#{key}' requires #{grid_filter_shape_message(shape)}",
          code: "invalid_value",
        )
      end

      # The required-shape phrase for one shape contract, embedded in the
      # `invalid_value` message. Mirrors `FilterCompiler.shape_message`; the
      # `nil` shape (a single-value operator) admits a scalar only.
      private def self.grid_filter_shape_message(shape : Symbol?) : String
        case shape
        when :array           then "a JSON array value"
        when :point_or_array  then "an ISO-8601 string or a JSON array value"
        when :scalar_or_array then "a scalar or a JSON array value"
        else                       "a single scalar value"
        end
      end

      # One `grid.sort` entry: a field key with an optional leading `-` for
      # descending. The entry must name a known, sortable field — the same
      # strict contract the list endpoint holds (`unknown_sort_field` /
      # `unsortable_field`).
      private def self.validate_grid_sort_entry(
        entry : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        index : Int32,
        errors : Array(ValidationError),
      ) : Nil
        key = entry.try(&.as_s?)
        if key.nil? || key.empty?
          errors << ValidationError.new(
            field: "config.grid.sort.#{index}",
            message: "sort entries must be field keys",
            code: "unknown_field",
          )
          return
        end
        col = key.starts_with?("-") ? key[1..] : key
        if col.empty?
          errors << ValidationError.new(
            field: "config.grid.sort.#{index}",
            message: "sort entry '#{key}' names no field",
            code: "unknown_field",
          )
          return
        end
        unless field_known?(defn, col)
          errors << ValidationError.new(
            field: "config.grid.sort.#{index}",
            message: "sort field '#{col}' is not a field of the parent doctype",
            code: "unknown_field",
          )
          return
        end
        return if grid_sortable_field?(defn, col)
        errors << ValidationError.new(
          field: "config.grid.sort.#{index}",
          message: "field '#{col}' cannot sort the grid — its type has no sort expression",
          code: "unsortable_field",
        )
      end

      # ── Stale-key pruning ───────────────────────────────────────────────

      # `surface` and its surface-specific rules — the create and update
      # doors call this once over the submitted config before `validate`.
      private def self.prune_config(
        config : JSON::Any,
        surface : String,
        defn : Doctype::DoctypeDefinition,
      ) : JSON::Any?
        case surface
        when "table", "grid"
          prune_columns(config, defn)
        when "calendar"
          prune_calendar(config, defn)
        when "kanban"
          prune_kanban(config, defn)
        else
          nil
        end
      end

      # Drops the column entries whose key the definition no longer carries.
      # Returns `nil` when every key survives, and a config with no `columns`
      # when the prune emptied it — the renderer's fallback then lists the
      # doctype's fields. A config that already carries no `columns` is left
      # alone (idempotent).
      private def self.prune_columns(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
      ) : JSON::Any?
        obj = config.as_h?
        return nil unless obj

        columns = obj["columns"]?.try(&.as_a?)
        return nil unless columns

        kept = columns.select { |column| column_key_known?(column, defn) }
        changed = kept.size != columns.size

        next_obj = obj.dup
        if kept.empty?
          # Empty columns are refused by the table rule — drop the key so
          # the renderer's fallback lists the doctype's fields instead.
          next_obj.delete("columns")
        else
          next_obj["columns"] = JSON::Any.new(kept)
        end
        changed = prune_grid_entries(next_obj, defn) || changed

        return nil unless changed

        # Return the config only when it actually changed — a rebuilt tree
        # equal to the input is not stale.
        next_any = JSON::Any.new(next_obj)
        return nil if next_any == config
        next_any
      end

      # Drops the stale `grid.sort` and `grid.filters` entries in place on
      # `obj` (a mutable copy of the config). A grid's sort entries and
      # filter targets name columns too — a dropped column must not keep a
      # sort the list endpoint would refuse as `unknown_sort_field`, nor a
      # filter it would refuse as `unknown_filter_field`. Returns `true`
      # when an entry was dropped.
      private def self.prune_grid_entries(
        obj : Hash(String, JSON::Any),
        defn : Doctype::DoctypeDefinition,
      ) : Bool
        grid = obj["grid"]?.try(&.as_h?)
        return false unless grid

        next_grid = grid.dup
        changed = false
        if sort = next_grid["sort"]?.try(&.as_a?)
          kept = sort.select { |entry| sort_entry_known?(entry, defn) }
          if kept.size != sort.size
            next_grid["sort"] = JSON::Any.new(kept)
            changed = true
          end
        end
        if filters = next_grid["filters"]?.try(&.as_h?)
          kept = filters.select { |key, _| filter_key_known?(key, defn) }
          if kept.size != filters.size
            next_grid["filters"] = JSON::Any.new(kept)
            changed = true
          end
        end

        obj["grid"] = JSON::Any.new(next_grid) if changed
        changed
      end

      # A `grid.filters` key survives when its bare field (the part before
      # the `__op` suffix, or the whole key for the bare `search` and the
      # reserved `parent_id`) is still known. The `search` pseudo-key and the
      # operator-shape rules belong to `validate`, which names them.
      private def self.filter_key_known?(
        key : String,
        defn : Doctype::DoctypeDefinition,
      ) : Bool
        return true if key == "search"
        return field_known?(defn, key) if key == PARENT_COLUMN_KEY
        field = key.split("__", 2).first
        return true if field == "search"
        field_known?(defn, field)
      end

      # A column survives when it carries no key (the required-field rule
      # owns that case) or its key is still known.
      private def self.column_key_known?(
        column : JSON::Any,
        defn : Doctype::DoctypeDefinition,
      ) : Bool
        key = column["key"]?.try(&.as_s?)
        key.nil? || key.empty? || field_known?(defn, key)
      end

      # ── Unknown-key refusal (create door) ───────────────────────────────

      # One `422 unknown_field` per entry `prune` would drop from the
      # submitted config — the same entries, so the message names the same
      # key and the field path matches the validate rule for that slot.
      private def self.unknown_key_errors(
        config : JSON::Any,
        surface : String,
        defn : Doctype::DoctypeDefinition,
      ) : Array(ValidationError)
        errors = [] of ValidationError
        case surface
        when "table", "grid"
          unknown_column_errors(config, defn, errors)
          unknown_sort_errors(config, defn, errors) if surface == "grid"
        when "calendar"
          discriminator = config["calendar"]?.try(&.as_h?).try(&.["discriminator"]?).try(&.as_s?)
          if discriminator && !discriminator.empty? && !field_known?(defn, discriminator)
            errors << ValidationError.new(
              field: "config.calendar.discriminator",
              message: "discriminator '#{discriminator}' is not a field of the parent doctype",
              code: "unknown_field",
            )
          end
        when "kanban"
          kanban = config["kanban"]?.try(&.as_h?)
          group_by = kanban.try(&.["group_by"]?).try(&.as_s?)
          if group_by && !group_by.empty? && !field_known?(defn, group_by)
            errors << ValidationError.new(
              field: "config.kanban.group_by",
              message: "group-by '#{group_by}' is not a field of the parent doctype",
              code: "unknown_field",
            )
          end
        end
        errors
      end

      private def self.unknown_column_errors(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        columns = config["columns"]?.try(&.as_a?)
        return unless columns
        columns.each_with_index do |column, index|
          next if column_key_known?(column, defn)
          key = column["key"]?.try(&.as_s?)
          errors << ValidationError.new(
            field: "config.columns.#{index}.key",
            message: "column '#{key}' is not a field of the parent doctype",
            code: "unknown_field",
          )
        end
      end

      private def self.unknown_sort_errors(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
        errors : Array(ValidationError),
      ) : Nil
        sort = config["grid"]?.try(&.as_h?).try(&.["sort"]?).try(&.as_a?)
        return unless sort
        sort.each_with_index do |entry, index|
          next if sort_entry_known?(entry, defn)
          key = entry.try(&.as_s?)
          col = key.try { |k| k.starts_with?("-") ? k[1..] : k }
          errors << ValidationError.new(
            field: "config.grid.sort.#{index}",
            message: "sort field '#{col}' is not a field of the parent doctype",
            code: "unknown_field",
          )
        end
      end

      # A `grid.sort` entry survives when it is not a string (the shape rule
      # owns that case) or names a known field.
      private def self.sort_entry_known?(
        entry : JSON::Any,
        defn : Doctype::DoctypeDefinition,
      ) : Bool
        key = entry.as_s?
        return true unless key
        col = key.starts_with?("-") ? key[1..] : key
        col.empty? || field_known?(defn, col)
      end

      # Clears a calendar discriminator the definition no longer declares, so
      # the view falls back to the renderer's default date field instead of
      # a discriminator that no longer exists. A declared field that cannot
      # serve the window is left to `validate`, which names it.
      private def self.prune_calendar(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
      ) : JSON::Any?
        obj = config.as_h?
        return nil unless obj
        calendar = obj["calendar"]?.try(&.as_h?)
        return nil unless calendar
        discriminator = calendar["discriminator"]?.try(&.as_s?)
        return nil if discriminator.nil? || discriminator.empty?
        return nil if field_known?(defn, discriminator)

        next_calendar = calendar.dup
        next_calendar.delete("discriminator")
        next_obj = obj.dup
        next_obj["calendar"] = JSON::Any.new(next_calendar)
        JSON::Any.new(next_obj)
      end

      # Clears a kanban `group_by` the definition no longer declares, so the
      # view falls back to the required-field rule the editor already
      # renders. A declared field that cannot group (wrong type, or no
      # `equality` capability) is left to `validate`, which names it.
      private def self.prune_kanban(
        config : JSON::Any,
        defn : Doctype::DoctypeDefinition,
      ) : JSON::Any?
        obj = config.as_h?
        return nil unless obj
        kanban = obj["kanban"]?.try(&.as_h?)
        return nil unless kanban
        return nil unless kanban["mode"]?.try(&.as_s?) == "values"
        group_by = kanban["group_by"]?.try(&.as_s?)
        return nil if group_by.nil? || group_by.empty?
        return nil if field_known?(defn, group_by)

        next_kanban = kanban.dup
        next_kanban.delete("group_by")
        next_obj = obj.dup
        next_obj["kanban"] = JSON::Any.new(next_kanban)
        JSON::Any.new(next_obj)
      end

      # True when `key` names a declared parent field, a system timestamp, or
      # — on an owned-child doctype (`member_of` set) — the system-managed
      # `parent_id` column. A child's standalone listing serves the parent
      # link from `meta.parent_id` (the wire meta carries it), so a saved
      # view may column it; a root doctype's rows never carry the key, and
      # the gate keeps refusing it there.
      private def self.field_known?(defn : Doctype::DoctypeDefinition, key : String) : Bool
        return true if SYSTEM_TIMESTAMP_FIELDS.includes?(key)
        return true if SYSTEM_ACTOR_FIELDS.includes?(key)
        return true if key == PARENT_COLUMN_KEY && defn.member_of
        defn.fields.has_key?(key)
      end

      # The grid edit rule: the field type is one the cell editors cover and
      # the schema does not lock it — `read_only`, `write_only`, or a
      # replicated field (the replication system owns the value; a caller
      # write answers 422). System timestamps never resolve here — they
      # render as columns but never edit.
      private def self.grid_writable_field?(defn : Doctype::DoctypeDefinition, key : String) : Bool
        field = defn.fields[key]?
        return false unless field
        return false if field.read_only? || field.write_only?
        return false if field.replicated?
        type_name = field.type.try(&.type_name)
        return false unless type_name
        GRID_WRITABLE_FIELD_TYPES.includes?(type_name)
      end

      # The grid sort rule: a system timestamp or a declared field whose type
      # has a sort expression (`Document::List.sort_expression_for`).
      private def self.grid_sortable_field?(defn : Doctype::DoctypeDefinition, key : String) : Bool
        return true if SYSTEM_TIMESTAMP_FIELDS.includes?(key)
        field = defn.fields[key]?
        return false unless field
        type_name = field.type.try(&.type_name)
        return false unless type_name
        GRID_SORTABLE_FIELD_TYPES.includes?(type_name)
      end

      # The grid filter rule: the key names a filterable target of the parent
      # doctype and carries an operator that target serves — the same contract
      # the listing compiles under (`FilterCompiler.validate_filters!`). A
      # declared field serves its derived `operators` set (already intersected
      # with the type ceiling); a system timestamp serves the comparison
      # family; `search` is the one bare-key production; `parent_id__eq` is
      # the reserved parent narrowing (`Document::List.PARENT_FILTER_KEY`),
      # equality only and only on an owned child — the same contract the
      # list route holds.
      private def self.grid_filter_serves?(defn : Doctype::DoctypeDefinition, key : String) : Bool
        field, op_suffix = Util::FilterSet.parse_filter_key(key)
        return true if field == "search" && !key.includes?("__")
        return false if field == "search"

        if SYSTEM_TIMESTAMP_FIELDS.includes?(field)
          return GRID_TIMESTAMP_FILTER_OPERATORS.includes?(op_suffix)
        end

        if SYSTEM_ACTOR_FIELDS.includes?(field)
          return GRID_ACTOR_FILTER_OPERATORS.includes?(op_suffix)
        end

        if field == PARENT_COLUMN_KEY
          return op_suffix == "eq" && !defn.member_of.nil?
        end

        field_def = defn.fields[field]?
        return false unless field_def
        op = Doctype::OPERATOR_BY_NAME[op_suffix]?
        return false unless op
        field_def.operators.includes?(op)
      end

      # The calendar rule: a range type serves its window natively; a
      # date / datetime needs both `gte` and `lte` on the field itself.
      private def self.serves_calendar_window?(defn : Doctype::DoctypeDefinition, key : String) : Bool
        return true if SYSTEM_TIMESTAMP_FIELDS.includes?(key)
        field = defn.fields[key]?
        return false unless field
        type_name = field.type.try(&.type_name)
        return false unless type_name && CALENDAR_DISCRIMINATOR_TYPES.includes?(type_name)
        return true if type_name == "period" || type_name == "dateperiod"

        operators = field.operators
        operators.includes?(Doctype::Operator::Gte) && operators.includes?(Doctype::Operator::Lte)
      end

      # The kanban values rule: a writable enum or boolean field that serves
      # `eq` (every lane filters `field__eq`). A replicated field never
      # qualifies — the lane move's write would answer 422.
      private def self.groupable_field?(defn : Doctype::DoctypeDefinition, key : String) : Bool
        field = defn.fields[key]?
        return false unless field
        return false if field.read_only? || field.write_only?
        return false if field.replicated?
        type_name = field.type.try(&.type_name)
        return false unless type_name && KANBAN_GROUP_BY_TYPES.includes?(type_name)

        field.operators.includes?(Doctype::Operator::Eq)
      end
    end
  end
end
