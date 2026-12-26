# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"

require "../../src/package"
require "../../src/doctype/seed"

# Specs for `Package::Upgrade` — the version-bump service (plan §4.4):
# the plan's drift and removed-doctypes lists, the relaxed multi-gap
# schema gate (package mode), the one-transaction merge, the template
# impact preview, and the `partially_upgraded` status.
#
# Each example installs v1 of the fixture package first (`Package::Install`),
# then drives the plan / call paths with a v2 envelope. The envelopes are
# built in memory like `install_spec.cr` does; the transport and HTTP
# concerns live in `http_routes_spec.cr`.

# A doctype content JSON for the fixture: `name` plus `schema_version`,
# the migrations map, and the migration script when a bump is in play.
def pkg_up_widget_content(schema_version : Int32) : String
  body = String.build do |io|
    io << %({"doctype": "Widget", "domain": "pkgsrc", "schema_version": #{schema_version}, )
    io << %("search": "{{ name }}", )
    io << %("fields": {"name": {"type": "string"}})
    if schema_version > 1
      migrations = (1...schema_version).map { |v| %("#{v}": "migrate_from_#{v}") }.join(", ")
      io << %(, "migrations": {#{migrations}})
      io << %(, "script": #{PKG_UP_MIGRATION_SCRIPT.to_json})
    end
    io << "}"
  end
  body
end

# The Lua script the bumped doctype carries — one function per migration
# step, the shape `ScriptValidator` requires.
PKG_UP_MIGRATION_SCRIPT = <<-LUA
  local export = {}
  function export.migrate_from_1(ctx)
    ctx.root.priority = ctx.root.priority or 'normal'
  end
  function export.migrate_from_2(ctx)
    ctx.root.priority = ctx.root.priority or 'low'
  end
  return export
  LUA

# The v1/v2 envelope factory: one `pkgsrc` domain with the `Widget`
# doctype, optionally a `Gadget` doctype (the one a later release drops),
# the `sales` role template, and optionally the `portal` app.
def pkg_up_envelope(
  version : String,
  widget_schema_version : Int32,
  with_gadget : Bool = false,
  with_template : Bool = true,
  widget_fields_extra : Bool = false,
  template_description : String = "template sales",
  migrates_from : String? = nil,
  with_app : Bool = false,
  expand_app_grants : Bool = false,
) : Facet::Package::Archive::Envelope
  yaml = String.build do |io|
    io << "format: 1\n"
    io << "name: pkgone\n"
    io << "version: #{version}\n"
    io << "title: pkgone title\n"
    io << "summary: pkgone summary\n"
    io << "publisher: amplitude\n"
    io << "license: Apache-2.0\n"
    io << "facet: \">=0.0.0\"\n"
    io << "provides:\n"
    io << "  domains: [pkgsrc]\n"
    io << "  role_templates: [sales]\n" if with_template
    io << "  apps: [portal]\n" if with_app
    io << "requires:\n  domains: [iam]\n"
    io << "migrates_from: \"#{migrates_from}\"\n" if migrates_from
  end
  manifest = Facet::Package::Manifest.parse(yaml)

  widget_json = pkg_up_widget_content(widget_schema_version)
  if widget_fields_extra
    widget_json = widget_json.sub(
      %("fields": {"name": {"type": "string"}}),
      %("fields": {"name": {"type": "string"}, "note": {"type": "string"}}),
    )
  end
  widget_content = JSON.parse(widget_json)
  widget_entry = Facet::Domain::Portable::Archive::Entry.new(
    widget_content, JSON.parse(%({"parent_id": "pkgsrc"})))

  doctypes = [{doctype: "pkgsrc.Widget", entry: widget_entry}]
  views = {} of String => Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry})
  view_content = JSON.parse(%({
    "parent_doctype": "pkgsrc.Widget",
    "kind": "view",
    "template": {"layout": "single"}
  }))
  views["pkgsrc.Widget"] = [{kind: "view", entry: Facet::Domain::Portable::Archive::Entry.new(
    view_content, JSON.parse(%({"parent_id": "pkgsrc.Widget"})))}]

  if with_gadget
    gadget_content = JSON.parse(%({
      "doctype": "Gadget",
      "domain": "pkgsrc",
      "schema_version": 1,
      "search": "{{ title }}",
      "fields": {"title": {"type": "string"}}
    }))
    gadget_entry = Facet::Domain::Portable::Archive::Entry.new(
      gadget_content, JSON.parse(%({"parent_id": "pkgsrc"})))
    doctypes << {doctype: "pkgsrc.Gadget", entry: gadget_entry}
  end

  domain_entry = Facet::Domain::Portable::Archive::Entry.new(
    JSON.parse(%({"description": "package bundle pkgsrc"})),
    JSON.parse(%({})),
  )
  bundle = Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: "pkgsrc",
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: domain_entry,
    doctypes: doctypes,
    document_views: views,
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    role_templates: [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
  )

  role_templates = with_template ? [pkg_up_template(template_description)] : [] of Facet::Domain::Portable::Archive::RoleTemplateEntry
  apps = [] of Facet::Package::Archive::App
  if with_app
    actions = expand_app_grants ? ["read", "write"] : ["read"]
    grants = actions.map do |action|
      {"target" => "pkgsrc.Widget", "actions" => [{"name" => action, "required" => true}]}
    end
    app_content = JSON.parse({
      "name"   => "Portal",
      "grants" => grants,
    }.to_json)
    apps << Facet::Package::Archive::App.new("portal", app_content,
      {"index.html" => "<html>portal</html>".to_slice})
  end
  Facet::Package::Archive::Envelope.new(
    manifest, [Facet::Package::Archive::DomainEntry.new("pkgsrc", bundle)],
    role_templates, [] of Facet::Package::Archive::Role,
    apps,
    {} of String => Array(Facet::Domain::Portable::Archive::DocumentEntry), nil,
  )
end

def pkg_up_template(description : String) : Facet::Domain::Portable::Archive::RoleTemplateEntry
  content = JSON.parse(%({
    "name": "sales",
    "label": "Sales Template",
    "description": #{description.to_json},
    "permissions": [{"action": "read", "on": "pkgsrc.Widget"}],
    "visible_tags": {"*.*": ["default"]}
  }))
  Facet::Domain::Portable::Archive::RoleTemplateEntry.new(
    "sales", Facet::Domain::Portable::Archive::Entry.new(content, JSON.parse(%({}))),
  )
end

def pkg_up_view_id(db, target : String) : String?
  db.query_one?(
    "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DocumentView' " \
    "AND deleted_at IS NULL AND content->>'parent_doctype' = $1",
    "#{target}.Widget", as: String)
end

# One projection row of the fixture's seed data, or nil when the row
# did not land.
def pkg_up_seed_row(db, domain : String, doctype : String, id : String) : JSON::Any?
  db.query_one?(
    "SELECT content FROM projections WHERE domain = $1 AND doc_type = $2 " \
    "AND id = $3 AND deleted_at IS NULL",
    domain, doctype, id, as: JSON::Any)
end

# The v2 envelope for the seed-drift specs: the Widget doctype gains
# the `note` field, and the seed section carries one Widget row that
# uses it (the row a kept v1 definition refuses) plus one Gadget row
# for the doctype that does not drift.
def pkg_up_seeded_envelope(version : String, widget_schema_version : Int32) : Facet::Package::Archive::Envelope
  base = pkg_up_envelope(version, widget_schema_version,
    with_gadget: true, widget_fields_extra: true)
  seed = {
    "pkgsrc.Widget" => [
      Facet::Domain::Portable::Archive::DocumentEntry.new(
        "pkgsrc.Widget.conflict",
        Facet::Domain::Portable::Archive::Entry.new(
          JSON.parse(%({"name": "Drifted", "note": "from v2"})),
          JSON.parse(%({})),
        ),
      ),
    ],
    "pkgsrc.Gadget" => [
      Facet::Domain::Portable::Archive::DocumentEntry.new(
        "pkgsrc.Gadget.okrow",
        Facet::Domain::Portable::Archive::Entry.new(
          JSON.parse(%({"title": "Kept"})),
          JSON.parse(%({})),
        ),
      ),
    ],
  }
  Facet::Package::Archive::Envelope.new(
    base.manifest, base.domains, base.role_templates, base.roles, base.apps,
    seed, nil)
end

# Drifts the Widget doctype the way a hand edit does: a same-version
# field addition through the editor door (additive edits stay legal).
# The live row keeps the v1 field set — no `note` — and the stored
# fingerprint no longer matches. The door also refreshes the
# definition cache, which the plan's per-row validation reads.
def pkg_up_drift_widget(db) : Nil
  Facet::Document::Update.call(db, "core", "DocType", "pkgsrc.Widget",
    %({"fields": {"name": {"type": "string"}, "hand_field": {"type": "string"}}}),
    Facet::RBAC::AuthContext.system, actioner_id: "system:test").should be_a(Facet::Document::Update::Result)
end

module Facet
  module Package
    describe Upgrade, tags: "db" do
      describe "plan" do
        it "answers the versions, surfaces, and an empty drift on a clean release" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_gadget: true)).should be_a(Install::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("2.0.0", 2, with_gadget: true))
            ok = plan.should be_a(Upgrade::Plan)
            ok.installed_version.should eq("1.0.0")
            ok.target_version.should eq("2.0.0")
            ok.domains.should eq([{provided: "pkgsrc", target: "pkgsrc"}])
            ok.doctypes.should eq(["pkgsrc.Gadget", "pkgsrc.Widget"])
            ok.role_templates.should eq(["sales"])
            ok.drift.should be_empty
            ok.removed_doctypes.should be_empty
            ok.template_impact.should be_empty
          end
        end

        it "accepts a multi-gap schema bump backed by a complete migration chain" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            # Widget jumps schema_version 1 -> 3 with migrations for both
            # steps; the strict +1 gate relaxes in package mode (plan D4).
            plan = Upgrade.plan(db, pkg_up_envelope("2.0.0", 3))
            plan.should be_a(Upgrade::Plan)
          end
        end

        it "refuses a schema bump without the migration entries" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            # schema_version 2 with no migrations: the same refusal the
            # editor and publish doors give. The gate runs inside the
            # merge — the plan is definition-level only.
            envelope = pkg_up_envelope("2.0.0", 2)
            entry = envelope.domains.first.bundle.doctypes.first[:entry]
            content = entry.content.as_h
            content.delete("migrations")
            content.delete("script")
            stripped = Facet::Package::Archive::Envelope.new(
              envelope.manifest,
              [Facet::Package::Archive::DomainEntry.new("pkgsrc",
                Facet::Domain::Portable::Archive::Bundle.new(
                  source_domain: "pkgsrc",
                  exported_at: "2026-01-01T00:00:00Z",
                  facet_version: "test",
                  domain: envelope.domains.first.bundle.domain,
                  doctypes: [{doctype: "pkgsrc.Widget",
                              entry:   Facet::Domain::Portable::Archive::Entry.new(
                                JSON.parse(content.to_json), entry.meta)}],
                  document_views: {} of String => Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry}),
                  collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
                  role_templates: [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
                ))],
              envelope.role_templates, envelope.roles, envelope.apps, envelope.seed, nil,
            )

            result = Upgrade.call(db, stripped)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("pkgsrc.Widget")

            # Nothing moved.
            content_row = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content_row["schema_version"].as_i.should eq(1)
          end
        end

        it "refuses a release whose version is not strictly newer" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("1.0.0", 1))
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("strictly newer")
          end
        end

        it "refuses a release whose migrates_from range excludes the installed version" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("3.0.0", 1, migrates_from: ">=2.0.0"))
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("migrates_from")
          end
        end

        it "refuses a package name that is not installed" do
          with_db do |db|
            reseed_installed_package(db)
            manifest = Facet::Package::Manifest.parse(<<-YAML
              format: 1
              name: otherpkg
              version: 1.0.0
              title: otherpkg title
              summary: otherpkg summary
              publisher: amplitude
              license: Apache-2.0
              facet: ">=0.0.0"
              provides:
                domains: [pkgsrc]
              requires:
                domains: [iam]
              YAML
            )
            envelope = pkg_up_envelope("1.0.0", 1)
            renamed = Facet::Package::Archive::Envelope.new(
              manifest, envelope.domains, envelope.role_templates,
              envelope.roles, envelope.apps, envelope.seed, nil)

            plan = Upgrade.plan(db, renamed)
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(404)
            err.message.should contain("otherpkg")
          end
        end

        it "lists a doctype the release no longer carries as removed" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_gadget: true)).should be_a(Install::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("2.0.0", 1))
            ok = plan.should be_a(Upgrade::Plan)
            ok.removed_doctypes.should eq(["pkgsrc.Gadget"])
          end
        end

        it "previews the role effect of a changed template" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("2.0.0", 1, template_description: "template sales v2"))
            ok = plan.should be_a(Upgrade::Plan)
            ok.template_impact.size.should eq(1)
          end
        end

        it "reports a deleted surface as drift" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            view_id = pkg_up_view_id(db, "pkgsrc").not_nil!
            Facet::Document::Delete.call(db, "core", "DocumentView", view_id,
              Facet::RBAC::AuthContext.system, actioner_id: "system:test").should be_a(Facet::Document::Delete::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("2.0.0", 1))
            ok = plan.should be_a(Upgrade::Plan)
            ok.drift.size.should eq(1)
            ok.drift.first.kind.should eq("document_view")
            ok.drift.first.state.should eq("deleted")
          end
        end

        it "reports a modified surface as drift" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            Facet::Document::Update.call(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales",
              %({"description": "hand edited"}), Facet::RBAC::AuthContext.system,
              actioner_id: "system:test", skip_authorization: true).should be_a(Facet::Document::Update::Result)

            plan = Upgrade.plan(db, pkg_up_envelope("2.0.0", 1))
            ok = plan.should be_a(Upgrade::Plan)
            ok.drift.size.should eq(1)
            ok.drift.first.kind.should eq("role_template")
            ok.drift.first.state.should eq("modified")
          end
        end

        it "lists a seed row the drifted doctype refuses as a seed conflict" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_gadget: true)).should be_a(Install::Result)

            # The hand edit keeps the v1 field set; the v2 seed row
            # names the `note` field the kept definition refuses.
            pkg_up_drift_widget(db)
            envelope = pkg_up_seeded_envelope("2.0.0", 2)

            plan = Upgrade.plan(db, envelope)
            ok = plan.should be_a(Upgrade::Plan)
            ok.drift.size.should eq(1)
            ok.drift.first.kind.should eq("doctype")
            ok.drift.first.id.should eq("pkgsrc.Widget")
            ok.seed_conflicts.size.should eq(1)
            ok.seed_conflicts.first.should contain(
              "seed/pkgsrc.Widget/pkgsrc.Widget.conflict.yml")
            ok.seed_conflicts.first.should contain(
              "targets the drifted doctype 'pkgsrc.Widget'")
            ok.seed_conflicts.first.should contain("note is not a defined field")
          end
        end
      end

      describe "call" do
        it "merges the release, refreshes the record, and reports the counters" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_gadget: true)).should be_a(Install::Result)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2))
            res = result.should be_a(Upgrade::Result)
            res.status.should eq("installed")
            res.doctypes_updated.should eq(1)
            res.doctypes_unchanged.should eq(0)
            res.role_templates_unchanged.should eq(1)
            res.skipped_surfaces.should eq(0)
            res.domain_documents_updated.should eq(0)
            res.warnings.size.should eq(1) # the removed Gadget doctype

            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["package_version"].as_s.should eq("2.0.0")
            record["status"].as_s.should eq("installed")
            record["upgraded_at"].as_s.should_not be_empty
          end
        end

        it "lands the bumped schema_version on the doctype" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            Upgrade.call(db, pkg_up_envelope("2.0.0", 3)).should be_a(Upgrade::Result)

            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(3)
            content["migrations"].as_h.keys.sort!.should eq(["1", "2"])
          end
        end

        it "stamps the merge writes system:package, seeds system:import" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            Upgrade.call(db, pkg_up_envelope("2.0.0", 2)).should be_a(Upgrade::Result)

            # The doctype merge rides the portable import with the
            # installer's stamp, not the import's `system:import` default.
            actioner = db.query_one(
              "SELECT actioner_id FROM mutations WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND doc_id = 'pkgsrc.Widget' AND action = 'update'",
              as: String)
            actioner.should eq("system:package")
          end
        end

        it "refuses a drifted surface with 409 and writes nothing" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            view_id = pkg_up_view_id(db, "pkgsrc").not_nil!
            Facet::Document::Delete.call(db, "core", "DocumentView", view_id,
              Facet::RBAC::AuthContext.system, actioner_id: "system:test")

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2))
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("customized")
            # The refusal enumerates the drifted surface (kind, id, state).
            err.message.should contain("document_view #{view_id} (deleted)")

            # Nothing moved.
            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(1)
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["package_version"].as_s.should eq("1.0.0")
          end
        end

        it "skips drifted surfaces under allow_partial and lands partially_upgraded" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            view_id = pkg_up_view_id(db, "pkgsrc").not_nil!
            Facet::Document::Delete.call(db, "core", "DocumentView", view_id,
              Facet::RBAC::AuthContext.system, actioner_id: "system:test")

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2), allow_partial: true)
            res = result.should be_a(Upgrade::Result)
            res.status.should eq("partially_upgraded")
            res.skipped_surfaces.should eq(1)
            res.doctypes_updated.should eq(1)

            # The doctype merged; the record carries the partial status.
            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(2)
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("partially_upgraded")

            # The skipped view's live (deleted) state stays as it is.
            pkg_up_view_id(db, "pkgsrc").should be_nil
          end
        end

        it "leaves a modified template untouched under allow_partial" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            Facet::Document::Update.call(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales",
              %({"description": "hand edited"}), Facet::RBAC::AuthContext.system,
              actioner_id: "system:test", skip_authorization: true)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2, template_description: "template sales v2"),
              allow_partial: true)
            res = result.should be_a(Upgrade::Result)
            res.status.should eq("partially_upgraded")
            res.role_templates_created.should eq(0)
            res.role_templates_updated.should eq(0)

            template = db.query_one(
              "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' " \
              "AND id = 'iam.RoleTemplate.sales' AND deleted_at IS NULL",
              as: JSON::Any)
            template["description"].as_s.should eq("hand edited")
          end
        end

        it "reconciles the domain document's hooks from the bundle (F4)" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            # v2's domain.yml carries hooks — the reconcile stamps them on
            # the target's core.Domain document.
            envelope = pkg_up_envelope("2.0.0", 2)
            domain_entry = envelope.domains.first.bundle.domain
            domain_content = domain_entry.content.as_h
            domain_content["hooks"] = JSON.parse("[]")
            rebuilt = Facet::Package::Archive::Envelope.new(
              envelope.manifest,
              [Facet::Package::Archive::DomainEntry.new("pkgsrc",
                Facet::Domain::Portable::Archive::Bundle.new(
                  source_domain: "pkgsrc",
                  exported_at: "2026-01-01T00:00:00Z",
                  facet_version: "test",
                  domain: Facet::Domain::Portable::Archive::Entry.new(
                    JSON.parse(domain_content.to_json), domain_entry.meta),
                  doctypes: envelope.domains.first.bundle.doctypes,
                  document_views: envelope.domains.first.bundle.document_views,
                  collection_views: envelope.domains.first.bundle.collection_views,
                  role_templates: [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
                ))],
              envelope.role_templates, envelope.roles, envelope.apps, envelope.seed, nil)

            result = Upgrade.call(db, rebuilt)
            res = result.should be_a(Upgrade::Result)
            res.domain_documents_updated.should eq(1)

            domain = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'Domain' " \
              "AND id = 'pkgsrc' AND deleted_at IS NULL",
              as: JSON::Any)
            domain["hooks"].as_a.should be_empty
            domain["description"].as_s.should eq("package bundle pkgsrc")
          end
        end

        it "lands every seed row when nothing drifts" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_gadget: true)).should be_a(Install::Result)

            # The merge brings Widget to v2 before the seed phase, so
            # the `note` row is a plain write — the filter is a no-op.
            result = Upgrade.call(db, pkg_up_seeded_envelope("2.0.0", 2))
            res = result.should be_a(Upgrade::Result)
            res.status.should eq("installed")
            res.seed_documents_created.should eq(2)
            res.warnings.should be_empty

            row = pkg_up_seed_row(db, "pkgsrc", "Widget", "pkgsrc.Widget.conflict").not_nil!
            row["note"].as_s.should eq("from v2")
            pkg_up_seed_row(db, "pkgsrc", "Gadget", "pkgsrc.Gadget.okrow").should_not be_nil
          end
        end

        it "skips a refused seed row under allow_partial and keeps the drifted definition" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_gadget: true)).should be_a(Install::Result)

            pkg_up_drift_widget(db)
            envelope = pkg_up_seeded_envelope("2.0.0", 2)

            result = Upgrade.call(db, envelope, allow_partial: true)
            res = result.should be_a(Upgrade::Result)
            res.status.should eq("partially_upgraded")
            res.skipped_surfaces.should eq(1)
            res.doctypes_updated.should eq(0)
            res.seed_documents_created.should eq(1) # only the Gadget row
            res.warnings.size.should eq(1)
            res.warnings.first.should contain(
              "seed row 'seed/pkgsrc.Widget/pkgsrc.Widget.conflict.yml' skipped:")
            res.warnings.first.should contain("note is not a defined field")
            res.warnings.first.should contain("(the drifted doctype keeps its definition)")

            # The refused row is absent; the non-drifted doctype's row
            # landed.
            pkg_up_seed_row(db, "pkgsrc", "Widget", "pkgsrc.Widget.conflict").should be_nil
            kept = pkg_up_seed_row(db, "pkgsrc", "Gadget", "pkgsrc.Gadget.okrow").not_nil!
            kept["title"].as_s.should eq("Kept")

            # The drifted doctype kept its live definition.
            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(1)
            content["fields"].as_h.keys.sort!.should eq(["hand_field", "name"])
          end
        end

        it "refuses a caller with create but not update on an existing surface" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            perms = [rbac_perm("create", "core.Domain"), rbac_perm("create", "iam.RoleTemplate")]
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgcreate",
              rbac_role(perms, "pkg_create_only"))

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("update on core.Domain")

            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(1)
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["package_version"].as_s.should eq("1.0.0")
          end
        end

        it "requires create for a surface the release adds" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_template: false)).should be_a(Install::Result)

            perms = [rbac_perm("update", "core.Domain"), rbac_perm("update", "iam.RoleTemplate")]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_update_only",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgupdateonly", role)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2, with_template: true), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("create on iam.RoleTemplate")
          end
        end

        it "refuses an app-scoped caller from applying packaged app changes" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_app: true)).should be_a(Install::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
              rbac_perm("update", "app.App"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_app_scoped_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            scope = Facet::RBAC::EffectiveScope.from_active_role(role)
            caller = Facet::RBAC::AuthContext.app_scoped("iam.Account.pkgscoped", role, scope, "app.App.portal")

            envelope = pkg_up_envelope("2.0.0", 2, with_app: true, expand_app_grants: true)
            result = Upgrade.call(db, envelope, caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("app-scoped callers cannot apply packaged app changes")

            app = db.query_one(
              "SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' " \
              "AND id = 'portal' AND deleted_at IS NULL",
              as: JSON::Any)
            actions = app["grants"].as_a.flat_map(&.["actions"].as_a).map(&.["name"].as_s)
            actions.should eq(["read"])

            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["package_version"].as_s.should eq("1.0.0")
          end
        end

        it "allows an operator caller to apply packaged app changes" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1, with_app: true)).should be_a(Install::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
              rbac_perm("update", "app.App"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_operator_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgoperator", role)

            envelope = pkg_up_envelope("2.0.0", 2, with_app: true, expand_app_grants: true)
            result = Upgrade.call(db, envelope, caller: caller)
            res = result.should be_a(Upgrade::Result)
            res.apps_updated.should eq(1)
            res.deployments_created.should eq(1)

            app = db.query_one(
              "SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' " \
              "AND id = 'portal' AND deleted_at IS NULL",
              as: JSON::Any)
            actions = app["grants"].as_a.flat_map(&.["actions"].as_a).map(&.["name"].as_s)
            actions.should eq(["read", "write"])
            app["active_deployment"].as_s.should start_with("app.Deployment.")
          end
        end

        it "refuses a caller holding only the domain and template surfaces when the release updates a doctype" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            perms = [rbac_perm("update", "core.Domain"), rbac_perm("update", "iam.RoleTemplate")]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgupgrader", role)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("update on core.DocType")

            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(1)
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["package_version"].as_s.should eq("1.0.0")
          end
        end

        it "allows a caller holding update on the existing surfaces" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgupgrader", role)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2), caller: caller)
            res = result.should be_a(Upgrade::Result)
            res.status.should eq("installed")

            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(2)
          end
        end

        it "refuses a caller without update on core.DocumentView" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_no_view_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgnoview", role)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("update on core.DocumentView")

            content = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DocType' " \
              "AND id = 'pkgsrc.Widget' AND deleted_at IS NULL",
              as: JSON::Any)
            content["schema_version"].as_i.should eq(1)
          end
        end

        it "refuses a caller without create on core.DocType for a doctype the release adds" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_no_doctype_create",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgdoccreate", role)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2, with_gadget: true), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("create on core.DocType")

            Facet::Util::Projections.exists?(db, "core", "DocType", "pkgsrc.Gadget").should be_false
          end
        end

        it "refuses a caller without create on a target doctype the seed rows land in" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
              rbac_perm("create", "core.DocType"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_no_seed_create",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 100,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkgseedcreate", role)

            result = Upgrade.call(db, pkg_up_seeded_envelope("2.0.0", 2), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("create on pkgsrc.Widget")

            pkg_up_seed_row(db, "pkgsrc", "Widget", "pkgsrc.Widget.conflict").should be_nil
          end
        end

        it "enforces the app grant ceiling on domain surfaces" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_granted_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: [
                rbac_perm("update", "core.Domain"),
                rbac_perm("update", "iam.RoleTemplate"),
                rbac_perm("update", "core.DocType"),
                rbac_perm("update", "core.DocumentView"),
              ],
              level: 100,
            )
            grant_role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_grant_ceiling",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: [
                rbac_perm("update", "core.Domain"),
                rbac_perm("update", "iam.RoleTemplate"),
                rbac_perm("update", "core.DocumentView"),
              ],
              level: 100,
            )
            scope = Facet::RBAC::EffectiveScope.from_active_role(grant_role)
            caller = Facet::RBAC::AuthContext.app_scoped("iam.Account.pkggrant", role, scope, "app.App.portal")

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("update on core.DocType")
          end
        end

        it "refuses a caller below the role-authority ceiling of a template" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_up_envelope("1.0.0", 1)).should be_a(Install::Result)

            Facet::Document::Create.call(db, "iam", "Roles", %({
              "name": "pkg_high_role",
              "level": 80,
              "description": "high role",
              "template_refs": ["sales"]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)

            perms = [
              rbac_perm("update", "core.Domain"),
              rbac_perm("update", "iam.RoleTemplate"),
              rbac_perm("update", "core.DocType"),
              rbac_perm("update", "core.DocumentView"),
            ]
            role = Facet::RBAC::ActiveRole.new(
              role_id: "pkg_low_upgrader",
              visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
              permissions: perms,
              level: 10,
            )
            caller = Facet::RBAC::AuthContext.authenticated("iam.Account.pkglowupgrader", role)

            result = Upgrade.call(db, pkg_up_envelope("2.0.0", 2, template_description: "template sales v2"), caller: caller)
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("Role authority refused this write")
            err.details.not_nil!.map(&.message).join(" ").should contain("above the caller level")

            template = db.query_one(
              "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' " \
              "AND id = 'iam.RoleTemplate.sales' AND deleted_at IS NULL",
              as: JSON::Any)
            template["description"].as_s.should eq("template sales")
          end
        end
      end
    end
  end
end
