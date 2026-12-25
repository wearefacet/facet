# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "json"

require "../../src/package"
require "../../src/doctype/seed"

# Specs for `Package::Install` — the fresh-install service. The envelope
# is built in memory (the archive reader has its own specs); the
# database-facing contract is what lives here: the verify/plan refusals,
# the one-transaction install order, the rename rewriting across the
# envelope's own surfaces, and the `core.InstalledPackage` record with
# its surfaces fingerprints.
#
# Each example re-seeds the corpus (`restore_seeded_baseline`) since the
# global per-spec truncation wipes it, and makes sure the
# `core.InstalledPackage` definition exists (a stale worker snapshot
# predating the seed directory would not carry it).

def pkg_manifest(
  name : String,
  version : String,
  domains : Array(String),
  templates : Array(String) = [] of String,
  apps : Array(String) = [] of String,
  requires : Array(String) = [] of String,
  facet : String = ">=0.0.0",
) : Facet::Package::Manifest
  yaml = String.build do |io|
    io << "format: 1\n"
    io << "name: #{name}\n"
    io << "version: #{version}\n"
    io << "title: #{name} title\n"
    io << "summary: #{name} summary\n"
    io << "publisher: amplitude\n"
    io << "license: Apache-2.0\n"
    io << "facet: \"#{facet}\"\n"
    io << "provides:\n"
    io << "  domains: [#{domains.join(", ")}]\n"
    io << "  role_templates: [#{templates.join(", ")}]\n" unless templates.empty?
    io << "  apps: [#{apps.join(", ")}]\n" unless apps.empty?
    io << "requires:\n  domains: [#{requires.join(", ")}]\n" unless requires.empty?
  end
  Facet::Package::Manifest.parse(yaml)
end

# A hand-built bundle for `domain`: one `Widget` doctype (string `name`),
# one document view, and the given role templates — the shape the
# installer drives the rewrite machinery with.
def pkg_bundle(
  domain : String,
  role_templates : Array(Facet::Domain::Portable::Archive::RoleTemplateEntry) = [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
) : Facet::Domain::Portable::Archive::Bundle
  domain_entry = Facet::Domain::Portable::Archive::Entry.new(
    JSON.parse(%({"description": "package bundle #{domain}"})),
    JSON.parse(%({})),
  )
  widget_content = JSON.parse(%({
    "doctype": "Widget",
    "domain": "#{domain}",
    "schema_version": 1,
    "search": "{{ name }}",
    "fields": {"name": {"type": "string"}}
  }))
  widget_entry = Facet::Domain::Portable::Archive::Entry.new(widget_content, JSON.parse(%({"parent_id": "#{domain}"})))
  view_content = JSON.parse(%({
    "parent_doctype": "#{domain}.Widget",
    "kind": "view",
    "template": {"layout": "single"}
  }))
  view_entry = Facet::Domain::Portable::Archive::Entry.new(view_content, JSON.parse(%({"parent_id": "#{domain}.Widget"})))
  Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: domain,
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: domain_entry,
    doctypes: [{doctype: "#{domain}.Widget", entry: widget_entry}],
    document_views: {"#{domain}.Widget" => [{kind: "view", entry: view_entry}]},
    collection_views: {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
    role_templates: role_templates,
  )
end

def pkg_template_entry(name : String, on_path : String) : Facet::Domain::Portable::Archive::RoleTemplateEntry
  content = JSON.parse(%({
    "name": #{name.to_json},
    "label": #{name.to_json},
    "description": "template #{name}",
    "permissions": [{"action": "read", "on": #{on_path.to_json}}],
    "visible_tags": {"*.*": ["default"]}
  }))
  Facet::Domain::Portable::Archive::RoleTemplateEntry.new(
    name, Facet::Domain::Portable::Archive::Entry.new(content, JSON.parse(%({}))),
  )
end

def pkg_envelope(
  manifest : Facet::Package::Manifest,
  domains : Array(Facet::Package::Archive::DomainEntry),
  role_templates : Array(Facet::Domain::Portable::Archive::RoleTemplateEntry) = [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
  roles : Array(Facet::Package::Archive::Role) = [] of Facet::Package::Archive::Role,
  apps : Array(Facet::Package::Archive::App) = [] of Facet::Package::Archive::App,
  seed : Hash(String, Array(Facet::Domain::Portable::Archive::DocumentEntry)) = {} of String => Array(Facet::Domain::Portable::Archive::DocumentEntry),
) : Facet::Package::Archive::Envelope
  Facet::Package::Archive::Envelope.new(manifest, domains, role_templates, roles, apps, seed, nil)
end

# The standard install fixture: one package `pkgone 1.0.0` providing the
# `pkgsrc` domain, the `sales` template, the `sales` suggested role, the
# `portal` app, and one seed row.
def pkg_envelope_full : Facet::Package::Archive::Envelope
  manifest = pkg_manifest("pkgone", "1.0.0", ["pkgsrc"],
    templates: ["sales"], apps: ["portal"])
  # The templates live in the envelope's `role_templates/` section — the
  # package flow — not inside the domain bundle.
  domains = [Facet::Package::Archive::DomainEntry.new("pkgsrc", pkg_bundle("pkgsrc"))]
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
  seed = {
    "pkgsrc.Widget" => [
      Facet::Domain::Portable::Archive::DocumentEntry.new(
        "pkgsrc.Widget.seedrow",
        Facet::Domain::Portable::Archive::Entry.new(
          JSON.parse(%({"name": "Acme"})),
          JSON.parse(%({})),
        ),
      ),
    ],
  }
  pkg_envelope(manifest, domains, [pkg_template_entry("sales", "pkgsrc.Widget")], roles, apps, seed)
end

def pkg_domain_exists?(db, name : String) : Bool
  Facet::Util::Projections.exists?(db, "core", "Domain", name)
end

def pkg_row(db, domain : String, doc_type : String, id : String) : JSON::Any?
  db.query_one?(
    "SELECT content FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
    domain, doc_type, id, as: JSON::Any)
end

# A real caller whose elected role carries the given authority level —
# the shape the level-ceiling gate judges (`verify_role_levels`).
def pkg_caller_at_level(level : Int32) : Facet::RBAC::AuthContext
  role = Facet::RBAC::ActiveRole.new(
    role_id: "pkg_caller",
    visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
    permissions: [] of Facet::RBAC::Permission,
    level: level,
  )
  Facet::RBAC::AuthContext.authenticated("iam.Account.pkgcaller", role)
end

module Facet
  module Package
    describe Install, tags: "db" do
      describe "plan" do
        it "refuses a target name a live domain already holds, naming the rename escape" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            Facet::Mutation::Client.create(db, "core", "Domain",
              doc_id: "pkgsrc", content: %({"description": "already here"}), actioner_id: "system:test")

            plan = Install.plan(db, envelope)
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("pkgsrc")
            err.message.should contain("--into pkgsrc=")
          end
        end

        it "refuses an --into key the package does not provide" do
          with_db do |db|
            reseed_installed_package(db)
            plan = Install.plan(db, pkg_envelope_full, into: {"nope" => "else"})
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("nope")
          end
        end

        it "refuses an unknown --roles name" do
          with_db do |db|
            reseed_installed_package(db)
            plan = Install.plan(db, pkg_envelope_full, roles: ["nope"])
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("nope")
          end
        end

        it "refuses a package whose facet range excludes this build" do
          with_db do |db|
            reseed_installed_package(db)
            manifest = pkg_manifest("pkgone", "1.0.0", ["pkgsrc"], facet: ">=999.0.0")
            envelope = pkg_envelope(manifest, [Facet::Package::Archive::DomainEntry.new("pkgsrc", pkg_bundle("pkgsrc"))])
            plan = Install.plan(db, envelope)
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("Facet")
          end
        end

        it "refuses a package whose required domain is missing" do
          with_db do |db|
            reseed_installed_package(db)
            manifest = pkg_manifest("pkgone", "1.0.0", ["pkgsrc"], requires: ["needsrc"])
            envelope = pkg_envelope(manifest, [Facet::Package::Archive::DomainEntry.new("pkgsrc", pkg_bundle("pkgsrc"))])
            plan = Install.plan(db, envelope)
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("needsrc")
          end
        end

        it "resolves the rename map and the section sizes on the plan" do
          with_db do |db|
            reseed_installed_package(db)
            plan = Install.plan(db, pkg_envelope_full, into: {"pkgsrc" => "pkgdst"}, roles: ["sales"])
            ok = plan.should be_a(Install::Plan)
            ok.domains.should eq([{provided: "pkgsrc", target: "pkgdst"}])
            ok.role_templates.should eq(["sales"])
            ok.roles.should eq(["sales"])
            ok.apps.should eq([Install::AppRights.new("portal", 1)])
            ok.seed_documents.should eq(1)
          end
        end
      end

      describe "call" do
        it "installs domains, templates, roles, apps, seed, and the record under a rename" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full

            result = Install.call(db, envelope, into: {"pkgsrc" => "pkgdst"}, roles: ["sales"])
            res = result.should be_a(Install::Result)
            res.domains.should eq([{provided: "pkgsrc", target: "pkgdst", created: true}])
            res.role_templates_created.should eq(1)
            res.roles_created.should eq(1)
            res.apps_created.should eq(1)
            res.deployments_created.should eq(1)
            res.seed_documents_created.should eq(1)
            res.surfaces.should be > 0

            # Domain and doctype landed under the renamed target.
            pkg_domain_exists?(db, "pkgdst").should be_true
            pkg_domain_exists?(db, "pkgsrc").should be_false
            pkg_row(db, "core", "DocType", "pkgdst.Widget").should_not be_nil

            # The template carries the package lineage and the rewritten
            # permission path.
            template = pkg_row(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales").not_nil!
            template["source"]["package"].as_s.should eq("pkgone")
            template["source"]["version"].as_s.should eq("1.0.0")
            template["permissions"][0]["on"].as_s.should eq("pkgdst.Widget")

            # The composed role derives its rights from the template.
            role = pkg_row(db, "iam", "Roles", "iam.Roles.sales").not_nil!
            role["template_refs"][0].as_s.should eq("sales")
            role["permissions"][0]["on"].as_s.should eq("pkgdst.Widget")
            role["description"].as_s.should eq("Sales role")

            # The app registered active with a hook-stamped client_id, a
            # rewritten grant, and an activated deployment. App row ids
            # are the bare slug; references carry the qualified form.
            app = pkg_row(db, "app", "App", "portal").not_nil!
            app["status"].as_s.should eq("active")
            app["client_id"].as_s.should_not be_empty
            app["grants"][0]["target"].as_s.should eq("pkgdst.Widget")
            deployment_id = app["active_deployment"].as_s.lchop("app.Deployment.")
            deployment = pkg_row(db, "app", "Deployment", deployment_id).not_nil!
            deployment["app_id"].as_s.should eq("app.App.portal")
            deployment["revision"].as_i.should eq(1)
            deployment["files"][0]["path"].as_s.should eq("index.html")
            deployment["files"][0]["file"].as_s.should_not be_empty

            # The seed row landed under the renamed identity.
            seed_row = pkg_row(db, "pkgdst", "Widget", "pkgdst.Widget.seedrow").not_nil!
            seed_row["name"].as_s.should eq("Acme")

            # The record: manifest identity, the name map, and one
            # surfaces entry per installed surface kind.
            record = pkg_row(db, "core", "InstalledPackage", "core.InstalledPackage.pkgone").not_nil!
            record["name"].as_s.should eq("pkgone")
            record["package_version"].as_s.should eq("1.0.0")
            record["installed_by"].as_s.should eq("system")
            record["domain_map"].as_h["pkgsrc"].as_s.should eq("pkgdst")
            record["status"].as_s.should eq("installed")
            surfaces = record["surfaces"].as_a
            kinds = surfaces.map(&.["kind"].as_s)
            kinds.should contain("doctype")
            kinds.should contain("document_view")
            kinds.should contain("role_template")
            kinds.should contain("app")
            widget_surface = surfaces.find! { |s| s["kind"].as_s == "doctype" && s["id"].as_s == "pkgdst.Widget" }
            widget_surface["fingerprint"].as_s.size.should eq(12)
          end
        end

        it "installs under the package's own names when no rename is given" do
          with_db do |db|
            reseed_installed_package(db)
            result = Install.call(db, pkg_envelope_full)
            res = result.should be_a(Install::Result)
            res.domains.should eq([{provided: "pkgsrc", target: "pkgsrc", created: true}])
            pkg_row(db, "pkgsrc", "Widget", "pkgsrc.Widget.seedrow").should_not be_nil
          end
        end

        it "stamps the installer's writes system:package and the seed rows system:import" do
          with_db do |db|
            reseed_installed_package(db)
            Install.call(db, pkg_envelope_full, roles: ["sales"]).should be_a(Install::Result)

            # The domain-bundle and role-template writes ride the portable
            # import machinery with the installer's stamp, not the import's
            # `system:import` default — the audit log answers "what did
            # this package touch" with one filter.
            {
              {"core", "Domain", "pkgsrc"},
              {"core", "DocType", "pkgsrc.Widget"},
              {"iam", "RoleTemplate", "iam.RoleTemplate.sales"},
              {"iam", "Roles", "iam.Roles.sales"},
              {"app", "App", "portal"},
              {"core", "InstalledPackage", "core.InstalledPackage.pkgone"},
            }.each do |domain, doc_type, doc_id|
              actioner = db.query_one(
                "SELECT actioner_id FROM mutations WHERE domain = $1 AND doc_type = $2 " \
                "AND doc_id = $3 AND action = 'create'",
                domain, doc_type, doc_id, as: String)
              actioner.should eq("system:package")
            end

            # The view id is a fresh ULID — assert the aggregate instead.
            db.query_one(
              "SELECT count(*) FROM mutations WHERE domain = 'core' AND doc_type = 'DocumentView' " \
              "AND action = 'create' AND actioner_id = 'system:package'",
              as: Int64).should eq(1)

            # The carve-out: seed rows keep the import machinery's stamp.
            actioner = db.query_one(
              "SELECT actioner_id FROM mutations WHERE domain = 'pkgsrc' AND doc_type = 'Widget' " \
              "AND doc_id = 'pkgsrc.Widget.seedrow' AND action = 'create'",
              as: String)
            actioner.should eq("system:import")
          end
        end

        it "refuses a name held by a hand-authored template and writes nothing" do
          with_db do |db|
            reseed_installed_package(db)
            Facet::Document::Create.call(db, "iam", "RoleTemplate", %({
              "name": "sales",
              "label": "hand made",
              "description": "hand-authored",
              "permissions": [{"action": "read", "on": "core.Domain"}]
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)

            result = Install.call(db, pkg_envelope_full, into: {"pkgsrc" => "pkgdst"})
            err = result.should be_a(Facet::ServiceError)
            err.status.should eq(422)
            err.message.should contain("hand-authored")

            # The one-transaction guarantee: the domain import that ran
            # before the template gate rolled back with it.
            pkg_domain_exists?(db, "pkgdst").should be_false
            pkg_row(db, "core", "InstalledPackage", "core.InstalledPackage.pkgone").should be_nil
          end
        end

        it "rolls the whole install back when a seed row is refused" do
          with_db do |db|
            reseed_installed_package(db)
            manifest = pkg_manifest("pkgbad", "1.0.0", ["pkgsrc"])
            domains = [Facet::Package::Archive::DomainEntry.new("pkgsrc", pkg_bundle("pkgsrc"))]
            seed = {
              "pkgsrc.Widget" => [
                Facet::Domain::Portable::Archive::DocumentEntry.new(
                  "pkgsrc.Widget.badrow",
                  Facet::Domain::Portable::Archive::Entry.new(
                    JSON.parse(%({"name": "Acme", "unknown_field": "x"})),
                    JSON.parse(%({})),
                  ),
                ),
              ],
            }
            envelope = pkg_envelope(manifest, domains, seed: seed)

            result = Install.call(db, envelope, into: {"pkgsrc" => "pkgdst"})
            result.should be_a(Facet::ServiceError)

            pkg_domain_exists?(db, "pkgdst").should be_false
            pkg_row(db, "core", "DocType", "pkgdst.Widget").should be_nil
            pkg_row(db, "core", "InstalledPackage", "core.InstalledPackage.pkgbad").should be_nil
          end
        end

        it "refuses a second install of the same package" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            Install.call(db, envelope).should be_a(Install::Result)

            second = Install.call(db, envelope)
            err = second.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("already installed")
          end
        end

        it "refuses an already-installed package before the rename dodge can reach the job" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            Install.call(db, envelope).should be_a(Install::Result)

            # The rename used to sidestep the domain-collision check and
            # let the job die mid-way on the app slug / record name; the
            # verify phase now refuses on the package's own record.
            plan = Install.plan(db, envelope, into: {"pkgsrc" => "pkgdst"})
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(409)
            err.message.should contain("already installed")
            err.message.should contain("pkgone")
          end
        end

        it "refuses a suggested role above the caller's level when a real caller drives the plan" do
          with_db do |db|
            reseed_installed_package(db)
            manifest = pkg_manifest("pkgelev", "1.0.0", ["pkgsrc"], templates: ["sales"])
            domains = [Facet::Package::Archive::DomainEntry.new("pkgsrc", pkg_bundle("pkgsrc"))]
            roles = [Facet::Package::Archive::Role.new("elevated", JSON.parse(%({
              "label": "Elevated role",
              "level": 90,
              "template_refs": ["sales"]
            })))]
            envelope = pkg_envelope(manifest, domains, [pkg_template_entry("sales", "pkgsrc.Widget")], roles)

            # The headless path (no caller) keeps the system-context
            # bypass — the level gate is a caller-driven rule.
            Install.plan(db, envelope, roles: ["elevated"]).should be_a(Install::Plan)

            caller = pkg_caller_at_level(40)
            plan = Install.plan(db, envelope, roles: ["elevated"], caller: caller)
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("elevated")
            err.message.should contain("(level 90)")
            err.message.should contain("(40)")

            # A caller at the role's level may tick it.
            Install.plan(db, envelope, roles: ["elevated"], caller: pkg_caller_at_level(90))
              .should be_a(Install::Plan)
          end
        end

        it "refuses a package that mints the anonymous role for a caller below the top level" do
          with_db do |db|
            reseed_installed_package(db)
            manifest = pkg_manifest("pkganon", "1.0.0", ["pkgsrc"], templates: ["sales"])
            domains = [Facet::Package::Archive::DomainEntry.new("pkgsrc", pkg_bundle("pkgsrc"))]
            roles = [Facet::Package::Archive::Role.new("anonymous", JSON.parse(%({
              "label": "Anonymous role",
              "level": 0,
              "template_refs": ["sales"]
            })))]
            envelope = pkg_envelope(manifest, domains, [pkg_template_entry("sales", "pkgsrc.Widget")], roles)

            plan = Install.plan(db, envelope, roles: ["anonymous"], caller: pkg_caller_at_level(30))
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.details.not_nil!.first.message.should contain("anonymous role")

            Install.plan(db, envelope, roles: ["anonymous"], caller: pkg_caller_at_level(100))
              .should be_a(Install::Plan)
          end
        end

        it "fails closed when the caller's elected role carries no usable level" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            levelless = Facet::RBAC::AuthContext.authenticated(
              "iam.Account.pkgcaller",
              rbac_role([] of Facet::RBAC::Permission, "levelless"),
            )
            plan = Install.plan(db, envelope, roles: ["sales"], caller: levelless)
            err = plan.should be_a(Facet::ServiceError)
            err.status.should eq(403)
            err.message.should contain("no usable authority level")

            # Nothing ticked — nothing to mint, no gate.
            Install.plan(db, envelope, caller: levelless).should be_a(Install::Plan)
          end
        end

        it "reinstalls over an uninstalled package: roles re-attach, apps reactivate, the record re-lands" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            Install.call(db, envelope, roles: ["sales"]).should be_a(Install::Result)
            Facet::Package::Uninstall.call(db, "pkgone").should be_a(Facet::Package::Uninstall::Result)

            # The state a prior uninstall kept: the detached role, the
            # disabled app, the uninstalled record; the domains dropped.
            detached = pkg_row(db, "iam", "Roles", "iam.Roles.sales").not_nil!
            detached["template_refs"].as_a.should be_empty
            pkg_row(db, "app", "App", "portal").not_nil!["status"].as_s.should eq("disabled")
            pkg_row(db, "core", "InstalledPackage", "core.InstalledPackage.pkgone")
              .not_nil!["status"].as_s.should eq("uninstalled")
            pkg_domain_exists?(db, "pkgsrc").should be_false

            result = Install.call(db, envelope, roles: ["sales"], actor_id: "op@test.facet")
            res = result.should be_a(Install::Result)
            res.roles_created.should eq(1)
            res.apps_created.should eq(1)
            res.deployments_created.should eq(1)

            # The role re-attached: the composition re-derived the rights
            # from the freshly landed template.
            role = pkg_row(db, "iam", "Roles", "iam.Roles.sales").not_nil!
            role["template_refs"][0].as_s.should eq("sales")
            role["permissions"][0]["on"].as_s.should eq("pkgsrc.Widget")

            # The app reactivated on the same row, with a new deployment
            # revision on top of the kept call log.
            app = pkg_row(db, "app", "App", "portal").not_nil!
            app["status"].as_s.should eq("active")
            app["client_id"].as_s.should_not be_empty
            deployment_id = app["active_deployment"].as_s.lchop("app.Deployment.")
            pkg_row(db, "app", "Deployment", deployment_id).not_nil!["revision"].as_i.should eq(2)

            # The record re-landed on the same doc id, attributed to the
            # reinstalling caller.
            record = pkg_row(db, "core", "InstalledPackage", "core.InstalledPackage.pkgone").not_nil!
            record["status"].as_s.should eq("installed")
            record["installed_by"].as_s.should eq("op@test.facet")
            record["domain_map"].as_h["pkgsrc"].as_s.should eq("pkgsrc")
          end
        end

        it "reinstalls with a rename: the reactivated app's grants follow the new domains" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            Install.call(db, envelope, roles: ["sales"]).should be_a(Install::Result)
            Facet::Package::Uninstall.call(db, "pkgone").should be_a(Facet::Package::Uninstall::Result)

            result = Install.call(db, envelope, into: {"pkgsrc" => "pkgdst"}, roles: ["sales"])
            result.should be_a(Install::Result)

            pkg_domain_exists?(db, "pkgdst").should be_true
            pkg_domain_exists?(db, "pkgsrc").should be_false

            # The app kept its slug but points at the renamed domain.
            app = pkg_row(db, "app", "App", "portal").not_nil!
            app["status"].as_s.should eq("active")
            app["grants"][0]["target"].as_s.should eq("pkgdst.Widget")

            # The role's recomposed rights follow the rename too.
            role = pkg_row(db, "iam", "Roles", "iam.Roles.sales").not_nil!
            role["permissions"][0]["on"].as_s.should eq("pkgdst.Widget")

            record = pkg_row(db, "core", "InstalledPackage", "core.InstalledPackage.pkgone").not_nil!
            record["status"].as_s.should eq("installed")
            record["domain_map"].as_h["pkgsrc"].as_s.should eq("pkgdst")
          end
        end

        it "reinstalls with the out-of-package template refs the role keeps" do
          with_db do |db|
            reseed_installed_package(db)
            envelope = pkg_envelope_full
            Install.call(db, envelope, roles: ["sales"]).should be_a(Install::Result)

            # An admin composes the suggested role with a template the
            # package does not own.
            Facet::Document::Create.call(db, "iam", "RoleTemplate", %({
              "name": "outside",
              "label": "Outside",
              "description": "template outside the package",
              "permissions": [{"action": "read", "on": "iam.Roles"}],
              "visible_tags": {"*.*": ["default"]}
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
            Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
              %({"template_refs": ["sales", "outside"]}), Facet::RBAC::AuthContext.system)
              .should be_a(Facet::Document::Update::Result)

            # The uninstall keeps the out-of-package ref; the reinstall
            # must not overwrite it with the descriptor's refs alone.
            Facet::Package::Uninstall.call(db, "pkgone").should be_a(Facet::Package::Uninstall::Result)
            detached = pkg_row(db, "iam", "Roles", "iam.Roles.sales").not_nil!
            detached["template_refs"].as_a.map(&.as_s).should eq(["outside"])

            Install.call(db, envelope, roles: ["sales"]).should be_a(Install::Result)

            # The role carries both: the package ref first (package
            # order), then the admin's ref — and the composed content
            # reflects both templates.
            role = pkg_row(db, "iam", "Roles", "iam.Roles.sales").not_nil!
            role["template_refs"].as_a.map(&.as_s).should eq(["sales", "outside"])
            ons = role["permissions"].as_a.map(&.["on"].as_s)
            ons.should contain("pkgsrc.Widget")
            ons.should contain("iam.Roles")
          end
        end

        it "grants the installing caller editorship on the package domains (F12-N8)" do
          with_db do |db|
            reseed_installed_package(db)
            Facet::Document::Create.call(db, "iam", "Account", %({
              "email": "op@test.facet",
              "name": "Package Operator"
            }), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)

            envelope = pkg_envelope_full
            # A headless install (the system actioner) grants nothing —
            # Editors.grant skips non-account actioners.
            Install.call(db, envelope).should be_a(Install::Result)
            editors = db.query_all(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DomainEditor' " \
              "AND deleted_at IS NULL AND content->>'domain' = 'pkgsrc'", as: JSON::Any)
            editors.size.should eq(0)

            # Drop and re-install as a real account: the caller becomes
            # the domain's first editor.
            Facet::Package::Uninstall.call(db, "pkgone").should be_a(Facet::Package::Uninstall::Result)
            Install.call(db, envelope, actor_id: "op@test.facet").should be_a(Install::Result)
            editors = db.query_all(
              "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DomainEditor' " \
              "AND deleted_at IS NULL AND content->>'domain' = 'pkgsrc'", as: JSON::Any)
            editors.size.should eq(1)
            editors[0]["account"].as_s.should eq("iam.Account.op@test.facet")
          end
        end
      end
    end
  end
end
