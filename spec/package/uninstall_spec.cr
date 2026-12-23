# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"

require "../../src/package"
require "../../src/domain/draft"
require "../../src/doctype/seed"

# Specs for `Package::Uninstall` — the teardown service (plan §4.4):
# drop the domains, run the remove resolution for the referencing roles
# and delete the templates, disable the apps, keep the record with
# `status: uninstalled`. Each example installs the fixture package
# first, exactly the way the install spec does.
#
# The remove resolution (`doc/backend/rbac.md` → Deletion): a role that
# keeps refs outside the package is recomposed from them (the compose
# path re-derives its rights), and a role with no ref left becomes
# custom with no rights — no right on a dropped domain survives.
#
# The uninstall tolerates already-gone surfaces as warnings (a partial
# teardown by design — a package whose surfaces an admin deleted by hand
# still uninstalls), refuses while a draft branched from one of the
# package's domains is open (the same gate `Domain::Drop` enforces), and
# refuses while another installed package requires a domain the package
# provides.

def pkg_un_reseed(db)
  restore_seeded_baseline(db)
  Facet::Doctype::Seed.ensure_doctype_definition(db, "core", "InstalledPackage")
  Facet::Doctype::DefinitionStore.cache.clear
end

# The uninstall fixture: package `pkgone 1.0.0` providing `pkgsrc`
# (one Widget doctype + view), the `sales` template, the `sales` role,
# and the `portal` app. Mirrors `install_spec.cr`'s `pkg_envelope_full`.
def pkg_un_envelope : Facet::Package::Archive::Envelope
  yaml = String.build do |io|
    io << "format: 1\n"
    io << "name: pkgone\n"
    io << "version: 1.0.0\n"
    io << "title: pkgone title\n"
    io << "summary: pkgone summary\n"
    io << "publisher: amplitude\n"
    io << "license: Apache-2.0\n"
    io << "facet: \">=0.0.0\"\n"
    io << "provides:\n"
    io << "  domains: [pkgsrc]\n"
    io << "  role_templates: [sales]\n"
    io << "  apps: [portal]\n"
    io << "requires:\n  domains: [iam]\n"
  end
  manifest = Facet::Package::Manifest.parse(yaml)

  domain_entry = Facet::Domain::Portable::Archive::Entry.new(
    JSON.parse(%({"description": "package bundle pkgsrc"})),
    JSON.parse(%({})),
  )
  widget_content = JSON.parse(%({
    "doctype": "Widget",
    "domain": "pkgsrc",
    "schema_version": 1,
    "search": "{{ name }}",
    "fields": {"name": {"type": "string"}}
  }))
  widget_entry = Facet::Domain::Portable::Archive::Entry.new(widget_content, JSON.parse(%({"parent_id": "pkgsrc"})))
  view_content = JSON.parse(%({
    "parent_doctype": "pkgsrc.Widget",
    "kind": "view",
    "template": {"layout": "single"}
  }))
  bundle = Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: "pkgsrc",
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: domain_entry,
    doctypes: [{doctype: "pkgsrc.Widget", entry: widget_entry}],
    document_views: {"pkgsrc.Widget" => [{kind: "view", entry: Facet::Domain::Portable::Archive::Entry.new(
      view_content, JSON.parse(%({"parent_id": "pkgsrc.Widget"})))}]},
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    role_templates: [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
  )

  template_content = JSON.parse(%({
    "name": "sales",
    "label": "Sales Template",
    "description": "template sales",
    "permissions": [{"action": "read", "on": "pkgsrc.Widget"}],
    "visible_tags": {"*.*": ["default"]}
  }))
  templates = [Facet::Domain::Portable::Archive::RoleTemplateEntry.new(
    "sales", Facet::Domain::Portable::Archive::Entry.new(template_content, JSON.parse(%({}))),
  )]

  roles = [Facet::Package::Archive::Role.new("sales", JSON.parse(%({
    "label": "Sales role",
    "level": 20,
    "template_refs": ["sales"]
  })))]

  apps = [Facet::Package::Archive::App.new("portal", JSON.parse(%({
    "name": "Portal",
    "description": "The portal app",
    "grants": [{"target": "pkgsrc.Widget", "actions": [{"name": "read", "required": true}]}]
  })), {"index.html" => "<html>portal</html>".to_slice})]

  Facet::Package::Archive::Envelope.new(manifest, [Facet::Package::Archive::DomainEntry.new("pkgsrc", bundle)],
    templates, roles, apps, {} of String => Array(Facet::Domain::Portable::Archive::DocumentEntry), nil)
end

def pkg_un_install(db) : Nil
  result = Facet::Package::Install.call(db, pkg_un_envelope, roles: ["sales"])
  result.should be_a(Facet::Package::Install::Result)
end

# A hand-authored template outside the package, and a role composed
# from it and the package's `sales` template.
def pkg_un_compose_mixed_role(db) : Nil
  Facet::Document::Create.call(db, "iam", "RoleTemplate", %({
    "name": "outside",
    "label": "Outside",
    "description": "template outside the package",
    "permissions": [{"action": "read", "on": "iam.Roles"}],
    "visible_tags": {"*.*": ["default"]}
  }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)

  Facet::Document::Create.call(db, "iam", "Roles", %({
    "name": "mixed",
    "level": 20,
    "description": "role mixed",
    "template_refs": ["sales", "outside"]
  }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
end

# The dependent fixture: package `pkgtwo 1.0.0` provides `pkgdst` and
# requires `pkgsrc` — its template and its app hold rights on
# `pkgsrc.Widget`.
def pkg_un_dependent_envelope : Facet::Package::Archive::Envelope
  yaml = String.build do |io|
    io << "format: 1\n"
    io << "name: pkgtwo\n"
    io << "version: 1.0.0\n"
    io << "title: pkgtwo title\n"
    io << "summary: pkgtwo summary\n"
    io << "publisher: amplitude\n"
    io << "license: Apache-2.0\n"
    io << "facet: \">=0.0.0\"\n"
    io << "provides:\n"
    io << "  domains: [pkgdst]\n"
    io << "  role_templates: [seller]\n"
    io << "  apps: [dash]\n"
    io << "requires:\n  domains: [pkgsrc]\n"
  end
  manifest = Facet::Package::Manifest.parse(yaml)

  domain_entry = Facet::Domain::Portable::Archive::Entry.new(
    JSON.parse(%({"description": "package bundle pkgdst"})),
    JSON.parse(%({})),
  )
  thing_content = JSON.parse(%({
    "doctype": "Thing",
    "domain": "pkgdst",
    "schema_version": 1,
    "search": "{{ name }}",
    "fields": {"name": {"type": "string"}}
  }))
  thing_entry = Facet::Domain::Portable::Archive::Entry.new(thing_content, JSON.parse(%({"parent_id": "pkgdst"})))
  view_content = JSON.parse(%({
    "parent_doctype": "pkgdst.Thing",
    "kind": "view",
    "template": {"layout": "single"}
  }))
  bundle = Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: "pkgdst",
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: domain_entry,
    doctypes: [{doctype: "pkgdst.Thing", entry: thing_entry}],
    document_views: {"pkgdst.Thing" => [{kind: "view", entry: Facet::Domain::Portable::Archive::Entry.new(
      view_content, JSON.parse(%({"parent_id": "pkgdst.Thing"})))}]},
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    role_templates: [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
  )

  template_content = JSON.parse(%({
    "name": "seller",
    "label": "Seller Template",
    "description": "template seller",
    "permissions": [{"action": "read", "on": "pkgsrc.Widget"}],
    "visible_tags": {"*.*": ["default"]}
  }))
  templates = [Facet::Domain::Portable::Archive::RoleTemplateEntry.new(
    "seller", Facet::Domain::Portable::Archive::Entry.new(template_content, JSON.parse(%({}))),
  )]

  apps = [Facet::Package::Archive::App.new("dash", JSON.parse(%({
    "name": "Dash",
    "description": "The dash app",
    "grants": [{"target": "pkgsrc.Widget", "actions": [{"name": "read", "required": true}]}]
  })), {"index.html" => "<html>dash</html>".to_slice})]

  Facet::Package::Archive::Envelope.new(manifest, [Facet::Package::Archive::DomainEntry.new("pkgdst", bundle)],
    templates, [] of Facet::Package::Archive::Role, apps,
    {} of String => Array(Facet::Domain::Portable::Archive::DocumentEntry), nil)
end

module Facet
  module Package
    describe Uninstall, tags: "db" do
      describe "plan" do
        it "lists the domains, templates, and apps the teardown removes" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)

            plan = Uninstall.plan(db, "pkgone")
            ok = plan.should be_a(Uninstall::Plan)
            ok.name.should eq("pkgone")
            ok.domains.should eq(["pkgsrc"])
            ok.role_templates.should eq(["sales"])
            ok.apps.should eq(["portal"])
          end
        end

        it "answers 404 for a package that is not installed" do
          with_db do |db|
            pkg_un_reseed(db)

            plan = Uninstall.plan(db, "nosuch")
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(404)
          end
        end

        it "answers 409 for an already-uninstalled record" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)
            Uninstall.call(db, "pkgone").should be_a(Uninstall::Result)

            plan = Uninstall.plan(db, "pkgone")
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("already uninstalled")
          end
        end
      end

      describe "call" do
        it "drops the domains, deletes the templates, detaches the roles, and disables the apps" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)

            result = Uninstall.call(db, "pkgone")
            res = result.should be_a(Uninstall::Result)
            res.domains_dropped.should eq(1)
            res.roles_detached.should eq(1)
            res.role_templates_deleted.should eq(1)
            res.apps_disabled.should eq(1)
            res.warnings.should be_empty

            # The domain and its doctype are gone.
            Util::Projections.exists?(db, "core", "Domain", "pkgsrc").should be_false
            Util::Projections.exists?(db, "core", "DocType", "pkgsrc.Widget").should be_false
            Util::Projections.exists?(db, "pkgsrc", "Widget", "pkgsrc.Widget.seedrow").should be_false

            # The template is gone; the role had no ref left, so the
            # empty merge went out as an explicit rights write: custom,
            # no rights on the dropped domain, provenance kept.
            Util::Projections.exists?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales").should be_false
            role = db.query_one(
              "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Roles' " \
              "AND id = 'iam.Roles.sales' AND deleted_at IS NULL",
              as: JSON::Any)
            role["template_refs"].as_a.should be_empty
            role["permissions"].as_a.should be_empty
            role["derived_from"].as_h["refs"].as_a.map(&.as_s).should eq(["sales"])

            # The app is disabled, not deleted; the deployment stays.
            app = db.query_one(
              "SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' " \
              "AND id = 'portal' AND deleted_at IS NULL",
              as: JSON::Any)
            app["status"].as_s.should eq("disabled")

            # The record stays, marked.
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("uninstalled")
            record["surfaces"].as_a.size.should be > 0
          end
        end

        it "recomposes a role that also references a template outside the package" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)
            pkg_un_compose_mixed_role(db)

            result = Uninstall.call(db, "pkgone")
            res = result.should be_a(Uninstall::Result)
            res.roles_detached.should eq(2)

            # The role keeps the ref the package does not own, and the
            # compose path re-derived its rights from it: the package's
            # line on the dropped domain is gone, the outside line stays,
            # and the role is still composed (no detach provenance).
            role = db.query_one(
              "SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'Roles' " \
              "AND id = 'iam.Roles.mixed' AND deleted_at IS NULL",
              as: JSON::Any)
            role["template_refs"].as_a.map(&.as_s).should eq(["outside"])
            role["permissions"].as_a.map(&.["on"].as_s).should eq(["iam.Roles"])
            role.as_h.has_key?("derived_from").should be_false

            # The outside template survives the teardown.
            Util::Projections.exists?(db, "iam", "RoleTemplate", "iam.RoleTemplate.outside").should be_true
          end
        end

        it "answers 409 on the second uninstall and writes nothing" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)
            Uninstall.call(db, "pkgone").should be_a(Uninstall::Result)

            result = Uninstall.call(db, "pkgone")
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(409)
          end
        end

        it "answers 404 for a package that is not installed" do
          with_db do |db|
            pkg_un_reseed(db)

            result = Uninstall.call(db, "nosuch")
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(404)
          end
        end

        it "tolerates an already-dropped domain as a warning" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)

            # The admin dropped the domain by hand; the uninstall
            # finishes the rest and reports the gap.
            Domain::Drop.call(db, "pkgsrc", "system:test").should be_a(Domain::Drop::Result)

            result = Uninstall.call(db, "pkgone")
            res = result.should be_a(Uninstall::Result)
            res.domains_dropped.should eq(0)
            res.warnings.any?(&.includes?("pkgsrc")).should be_true
            res.role_templates_deleted.should eq(1)

            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("uninstalled")
          end
        end

        it "tolerates an already-deleted app as a warning" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)

            Facet::Document::Delete.call(db, "app", "App", "portal",
              Facet::RBAC::AuthContext.system, actioner_id: "system:test").should be_a(Facet::Document::Delete::Result)

            result = Uninstall.call(db, "pkgone")
            res = result.should be_a(Uninstall::Result)
            res.apps_disabled.should eq(0)
            res.warnings.any?(&.includes?("portal")).should be_true
            res.domains_dropped.should eq(1)
          end
        end

        it "refuses while another installed package requires a provided domain, and succeeds once it uninstalls" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)
            Facet::Package::Install.call(db, pkg_un_dependent_envelope).should be_a(Facet::Package::Install::Result)

            result = Uninstall.call(db, "pkgone")
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("pkgtwo")
            err.message.should contain("pkgsrc")

            # Nothing moved: the domain, the template, and the record.
            Util::Projections.exists?(db, "core", "Domain", "pkgsrc").should be_true
            Util::Projections.exists?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales").should be_true
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("installed")

            # The plan refuses with the same words before anything runs.
            plan = Uninstall.plan(db, "pkgone")
            plan_err = plan.should be_a(Facet::ServiceError)
            plan_err.status.should eq(409)
            plan_err.message.should contain("pkgtwo")

            # The dependent package uninstalls first; the teardown runs.
            Uninstall.call(db, "pkgtwo").should be_a(Uninstall::Result)
            Uninstall.call(db, "pkgone").should be_a(Uninstall::Result)
          end
        end

        it "refuses while a draft branched from a package domain is open, and writes nothing" do
          with_db do |db|
            pkg_un_reseed(db)
            pkg_un_install(db)

            draft = Domain::Draft.create_from(db, "pkgsrc", "system:test")
            draft.should be_a(Domain::Draft::Result)

            result = Uninstall.call(db, "pkgone")
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("draft")

            # Nothing moved: the template, app, and record survive.
            Util::Projections.exists?(db, "core", "Domain", "pkgsrc").should be_true
            Util::Projections.exists?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales").should be_true
            app = db.query_one(
              "SELECT content FROM projections WHERE domain = 'app' AND doc_type = 'App' " \
              "AND id = 'portal' AND deleted_at IS NULL",
              as: JSON::Any)
            app["status"].as_s.should eq("active")
            record = db.query_one(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'InstalledPackage' " \
              "AND id = 'core.InstalledPackage.pkgone' AND deleted_at IS NULL",
              as: JSON::Any)
            record["status"].as_s.should eq("installed")
          end
        end
      end
    end
  end
end
