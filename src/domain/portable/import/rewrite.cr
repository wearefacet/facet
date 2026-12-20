# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

module Facet
  module Domain
    module Portable
      module Import
        # ── Helpers — content rewrite ────────────────────────────────────

        # Rewrites a bundled `core.Domain` content so id/draft match the
        # target identity. The `id` field is the projection id (also the
        # domain name) — it is implicit, but the body may also carry a
        # `name` field for the display name; we preserve that.
        private def self.rewrite_domain(content : JSON::Any, target_domain : String) : JSON::Any
          h = content.as_h? || {} of String => JSON::Any
          h = h.dup
          h["id"] = JSON::Any.new(target_domain)
          h["draft"] = JSON::Any.new(false)
          JSON::Any.new(h)
        end

        # Returns the qualified doctype id under the target domain. The
        # bundle carries the source qualified id (e.g. `crm.Widget`) and
        # the source domain name; rewriting the leading `"{source}."`
        # prefix with `"{target}."` produces the target id.
        #
        # The rewrite is by *domain segment*, not by string prefix — a
        # doctype named `crm.crm` must not be turned into
        # `targetdomain.crm` by a naive prefix replace. We split on the
        # first `.` and verify the leading segment equals the source
        # domain; if it does not, the doctype's `domain` field would not
        # have matched Export's `fetch_doctypes` filter either, so we
        # leave it untouched. The rewrite itself is the shared
        # `rewrite_leading_segment` primitive.
        private def self.target_qualified_name(
          source_qualified : String,
          source_domain : String,
          target_domain : String,
        ) : String
          rewrite_leading_segment(source_qualified, source_domain, target_domain)
        end

        # Rewrites `value` if it starts with `{source}.`, splitting on the
        # first `.` exactly as `target_qualified_name` does.
        private def self.rewrite_leading_segment(
          value : String,
          source_domain : String,
          target_domain : String,
        ) : String
          Portable::Rewrite.leading_segment(value, {source_domain => target_domain})
        end

        # Removes the `$force` key from a content root. The flag is
        # per-operation (`Doctype::Update` reads it from the raw request
        # body and never persists it — `compute_diff` serializes the
        # parsed struct, which has no `$force` property). The import
        # strips it explicitly instead, so the stored `core.DocType` row
        # never carries it and a re-export stays round-trip clean.
        private def self.strip_force(content : JSON::Any) : JSON::Any
          h = content.as_h? || {} of String => JSON::Any
          return content unless h.has_key?("$force")
          h = h.dup
          h.delete("$force")
          JSON::Any.new(h)
        end

        # Returns `meta` with `parent_id` rewritten to `new_parent`.
        private def self.remap_parent_id(meta : JSON::Any, new_parent : String) : JSON::Any
          h = meta.as_h? || {} of String => JSON::Any
          h = h.dup
          h["parent_id"] = JSON::Any.new(new_parent)
          JSON::Any.new(h)
        end

        # Rewrites a bundled `core.DocumentView` content's
        # `parent_doctype` field from the source qualified id to the
        # target — mirrors `Domain::Copy.make_parent_doctype_transformer`.
        # `kind` is preserved (it is the view's identity). Every `doctype`
        # a `relation` node names inside the template is relinked from
        # `{source}.…` to `{target}.…` through the shared
        # `PublishGate.relink_document_view_template`, so an imported form
        # resolves its child definitions under the target domain.
        private def self.rewrite_document_view(
          content : JSON::Any,
          target_domain : String,
          kind : String,
          target_qualified : String,
          source_domain : String,
        ) : JSON::Any
          h = content.as_h? || {} of String => JSON::Any
          h = h.dup
          h["parent_doctype"] = JSON::Any.new(target_qualified) if h["parent_doctype"]?
          template = h["template"]?
          if template
            h["template"] = Facet::Domain::PublishGate.relink_document_view_template(template, source_domain, target_domain)
          end
          JSON::Any.new(h)
        end

        # Rewrites a bundled `iam.RoleTemplate` content under `--into`:
        # every `permissions[].on` path, every `permissions[].except[]`
        # path, and every `visible_tags` map key whose leading segment is
        # `{source}.` becomes `{target}.`. `except[]` carries doctype
        # paths exactly like `on` does — a missed `except` entry would
        # leave the renamed line excluding a target that no longer
        # exists. Without the rewrite the imported templates govern a
        # domain name that no longer exists and every line goes dangling
        # (`Domain::Check` would warn `dangling_template_path`).
        #
        # No-op when the domains are equal. A line or key without the
        # leading `{source}.` segment (a cross-domain path, a `*.*`
        # wildcard, a bare non-matching domain) is left untouched.
        # Delegates to the shared map-based `Portable::Rewrite` primitives.
        private def self.rewrite_template_content(
          content : JSON::Any,
          source_domain : String,
          target_domain : String,
        ) : JSON::Any
          return content if source_domain == target_domain
          Portable::Rewrite.template_content(content, {source_domain => target_domain})
        end

        # Returns `meta` with `parent_id` removed (top-level documents
        # like `core.Domain` are not children).
        private def self.drop_parent_id(meta : JSON::Any) : JSON::Any
          h = meta.as_h? || {} of String => JSON::Any
          h = h.dup
          h.delete("parent_id")
          JSON::Any.new(h)
        end

        # ── Helpers — display-name backfill ─────────────────────────────

        # Rows per keyset batch of the backfill scan. Bounds the scan's
        # memory: a 1M-row doctype never holds its corpus in RAM.
        private BACKFILL_BATCH = 5_000

        # Recomputes `display_name` for every document of the doctype whose
        # qualified id is `source_qualified`, once those rows live under
        # `target_domain`, when the `display_name` template contains at
        # least one `$<field>` token naming a `reference` field. Plain-field
        # templates were already correct at write time, so they are
        # skipped. Runs post-commit on the caller's connection.
        #
        # A doctype whose definition declares no `search` template derives
        # its `search` corpus from the display_name (B-115), so the same
        # UPDATE refreshes that corpus from the new label. A templated
        # corpus is left untouched — its reference variables are not
        # refreshed on this path either.
        private def self.refresh_reference_display_names(
          db : DB::Connection,
          source_qualified : String,
          source_domain : String,
          target_domain : String,
        ) : Nil
          target_qualified = target_qualified_name(source_qualified, source_domain, target_domain)
          domain_segment, _, doctype_segment = target_qualified.partition('.')

          defn = Doctype::DefinitionStore.fetch(db, target_qualified)
          return unless defn
          template = defn.display_name
          return if template.nil? || template.empty?
          return unless template_references_any_field?(template, defn)

          search_template = defn.search

          # Keyset batches on `id`: each batch runs the same two-pass
          # render — a recording pass collects the tokens, one query per
          # target doctype fetches the stored labels, and the second
          # render computes the final values — never one query per row.
          begin
            last_id = ""
            loop do
              rows = db.query_all(
                "SELECT id, content, display_name FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL AND id > $3 ORDER BY id LIMIT #{BACKFILL_BATCH}",
                domain_segment, doctype_segment, last_id,
              ) do |rs|
                {rs.read(String), rs.read(JSON::Any), rs.read(String?)}
              end
              break if rows.empty?
              last_id = rows.last[0]

              tokens = Set({String, String}).new
              rows.each do |(_, content, _)|
                recorder = RecordingResolver.new
                display = Document::DisplayName.compute(defn, content, recorder)
                Document::Search.compute(defn, content, recorder, display)
                tokens.concat(recorder.tokens)
              end
              resolver = MapResolver.new(prefetch_display_names(db, tokens))

              rows.each do |(doc_id, content, current_dn)|
                new_dn = Document::DisplayName.compute(defn, content, resolver)
                next if new_dn == current_dn

                if search_template.nil? || search_template.empty?
                  new_search = Document::Search.compute(defn, content, resolver, new_dn)
                  db.exec(
                    "UPDATE projections SET display_name = $1, search = $2, updated_at = now() WHERE domain = $3 AND doc_type = $4 AND id = $5",
                    new_dn, new_search, domain_segment, doctype_segment, doc_id,
                  )
                else
                  db.exec(
                    "UPDATE projections SET display_name = $1, updated_at = now() WHERE domain = $2 AND doc_type = $3 AND id = $4",
                    new_dn, domain_segment, doctype_segment, doc_id,
                  )
                end
              end
            end
          rescue ex : Templating::Error
            # This backfill runs after the import committed. A legacy
            # template that fails to render must not turn a committed
            # import into an unhandled failure.
            Log.warn { "Skipping display_name backfill for #{target_qualified}: #{ex.message}" }
          end
        end

        # Records every reference a render dereferences instead of
        # querying — the first pass of the two-pass label refresh. The
        # recorded tokens resolve in one batched query per doctype.
        private class RecordingResolver < Templating::ReferenceResolver
          getter tokens = Set({String, String}).new

          def resolve(qualified_target_doctype : String, doc_id : String) : String?
            @tokens << {qualified_target_doctype, doc_id}
            nil
          end
        end

        # Serves pre-resolved labels from the batched prefetch.
        private class MapResolver < Templating::ReferenceResolver
          def initialize(@map : Hash(String, String))
          end

          def resolve(qualified_target_doctype : String, doc_id : String) : String?
            @map["#{qualified_target_doctype}\x1f#{doc_id}"]?
          end
        end

        # Resolves the recorded reference tokens against the database in
        # one query per target doctype — the batched form of
        # `DatabaseReferenceResolver`'s per-row lookup, including its
        # opaque-id fallback (the projection id may be the qualified value
        # itself, or the bare id with the `{domain}.{Doctype}.` prefix
        # stripped). Returns the map `MapResolver` serves from.
        private def self.prefetch_display_names(
          db : DB::Connection,
          tokens : Set({String, String}),
        ) : Hash(String, String)
          map = {} of String => String
          return map if tokens.empty?

          tokens.group_by(&.[0]).each do |qualified, pairs|
            dot = qualified.index('.')
            next unless dot && dot > 0
            domain = qualified[0...dot]
            doctype = qualified[(dot + 1)..]

            candidates = Set(String).new
            lookup = {} of String => Array({String, String})
            pairs.each do |(_, doc_id)|
              [doc_id, opaque_id(doc_id, qualified)].each do |candidate|
                candidates << candidate
                (lookup[candidate] ||= [] of {String, String}) << {qualified, doc_id}
              end
            end

            db.query(
              "SELECT id, display_name FROM projections " \
              "WHERE domain = $1 AND doc_type = $2 AND id = ANY($3)",
              domain, doctype, candidates.to_a,
            ) do |rs|
              rs.each do
                id = rs.read(String)
                label = rs.read(String?)
                next unless label
                lookup[id]?.try do |hits|
                  hits.each { |(q, d)| map["#{q}\x1f#{d}"] = label }
                end
              end
            end
          end
          map
        end

        # The opaque form of a reference value — the qualified value with
        # its `{domain}.{Doctype}.` prefix stripped, when it carries one.
        private def self.opaque_id(doc_id : String, qualified_doctype : String) : String
          prefix = "#{qualified_doctype}."
          doc_id.starts_with?(prefix) ? doc_id[prefix.size..] : doc_id
        end

        # Returns true if `template` references at least one field (root
        # variable) that is a `reference` field on `defn`. Only such
        # references can have been mis-resolved by ordering during the
        # source export — plain-field templates were already correct at
        # write time.
        private def self.template_references_any_field?(
          template : String,
          defn : Doctype::DoctypeDefinition,
        ) : Bool
          Templating::Engine.roots(template).any? do |root|
            field = defn.fields[root]?
            field && field.reference?
          end
        rescue ex : Templating::Error
          # A legacy template may use a tag that inspection does not
          # support. Skip the post-commit refresh instead of raising after
          # the import committed.
          Log.warn { "Skipping display_name backfill: cannot inspect template: #{ex.message}" }
          false
        end
      end
    end
  end
end
