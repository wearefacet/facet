# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"
require "../../../src/domain/portable"
require "../../../src/rbac"

# Direct-service specs for `Domain::Portable::Import.authorization_error`
# and `Import.documents_authorization_error` — the preflight the HTTP import
# route, the import job, and the package upgrade run before any write.

private def ia_doctypes(
  qualified : String = "srcd.Widget",
  source : String = "srcd",
) : Array({doctype: String, entry: Facet::Domain::Portable::Archive::Entry})
  [{doctype: qualified, entry: archive_entry(
    %({"doctype": "Widget", "domain": "#{source}", "schema_version": 1, "fields": {"name": {"type": "string"}}}),
    %({"parent_id": "#{source}"}),
  )}]
end

private def ia_bundle(
  *,
  source : String = "srcd",
  doctypes : Array({doctype: String, entry: Facet::Domain::Portable::Archive::Entry})? = nil,
  document_views : Hash(String, Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry})) = {} of String => Array({kind: String, entry: Facet::Domain::Portable::Archive::Entry}),
  collection_views : Hash(String, Array(Facet::Domain::Portable::Archive::CollectionView)) = {} of String => Array(Facet::Domain::Portable::Archive::CollectionView),
  documents : Hash(String, Array(Facet::Domain::Portable::Archive::DocumentEntry)) = {} of String => Array(Facet::Domain::Portable::Archive::DocumentEntry),
  role_templates : Array(Facet::Domain::Portable::Archive::RoleTemplateEntry) = [] of Facet::Domain::Portable::Archive::RoleTemplateEntry,
) : Facet::Domain::Portable::Archive::Bundle
  Facet::Domain::Portable::Archive::Bundle.new(
    source_domain: source,
    exported_at: "2026-01-01T00:00:00Z",
    facet_version: "test",
    domain: archive_entry(%({"description": "import authorization test"})),
    doctypes: doctypes || ia_doctypes(source: source),
    document_views: document_views,
    collection_views: collection_views,
    documents: documents,
    role_templates: role_templates,
  )
end

private def ia_auth(
  perms : Array(Facet::RBAC::Permission),
  level : Int32? = nil,
) : Facet::RBAC::AuthContext
  role = Facet::RBAC::ActiveRole.new(
    role_id: "ia_test_role",
    visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
    permissions: perms,
    level: level,
  )
  Facet::RBAC::AuthContext.authenticated("iam.Account.ia_test", role)
end

private def ia_seed_doctype(db, qualified : String, domain : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: qualified,
    content: %({"doctype": "Widget", "domain": "#{domain}", "schema_version": 1, "fields": {"name": {"type": "string"}}}),
    meta: %({"parent_id": "#{domain}"}),
    actioner_id: "system:test",
  )
end

private def ia_seed_view(db, parent_qualified : String, kind : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "DocumentView",
    doc_id: "#{parent_qualified}.#{kind}",
    content: %({"parent_doctype": "#{parent_qualified}", "kind": "#{kind}"}),
    meta: %({"parent_id": "#{parent_qualified}"}),
    actioner_id: "system:test",
  )
end

describe "Domain::Portable::Import authorization preflight", tags: "db" do
  before_each do
    with_db do |db|
      restore_seeded_baseline(db)
      Facet::Doctype::DefinitionStore.cache.clear
    end
  end

  describe "doctypes" do
    it "requires create on core.DocType for a fresh import" do
      with_db do |db|
        bundle = ia_bundle
        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "fresh", false, ia_auth([] of Facet::RBAC::Permission))
        error = expect_service_error(denied, 403)
        error.message.should eq("Forbidden — missing create on core.DocType")

        forced = Facet::Domain::Portable::Import.authorization_error(db, bundle, "fresh", false,
          ia_auth([rbac_perm("create", "core.DocType")]))
        forced.should be_nil
      end
    end

    it "requires update on an existing target doctype on merge" do
      with_db do |db|
        ia_seed_doctype(db, "srcd.Widget", "srcd")
        bundle = ia_bundle

        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", true,
          ia_auth([rbac_perm("create", "core.DocType")]))
        error = expect_service_error(denied, 403)
        error.message.should eq("Forbidden — missing update on core.DocType")

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", true,
          ia_auth([rbac_perm("update", "core.DocType")]))
        allowed.should be_nil
      end
    end

    it "requires create on a new target doctype on merge" do
      with_db do |db|
        bundle = ia_bundle

        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([rbac_perm("update", "core.DocType")]))
        error = expect_service_error(denied, 403)
        error.message.should eq("Forbidden — missing create on core.DocType")

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([rbac_perm("create", "core.DocType")]))
        allowed.should be_nil
      end
    end
  end

  describe "document views" do
    it "requires create on core.DocumentView for a fresh bundled view" do
      with_db do |db|
        bundle = ia_bundle(document_views: {
          "srcd.Widget" => [{kind: "view", entry: archive_entry(
            %({"parent_doctype": "srcd.Widget", "kind": "view"}),
            %({"parent_id": "srcd.Widget"}),
          )}],
        })

        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "fresh", false,
          ia_auth([rbac_perm("create", "core.DocType")]))
        error = expect_service_error(denied, 403)
        error.message.should eq("Forbidden — missing create on core.DocumentView")

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "fresh", false,
          ia_auth([rbac_perm("create", "core.DocType"), rbac_perm("create", "core.DocumentView")]))
        allowed.should be_nil
      end
    end

    it "requires update on a matching live view and delete on a removed one on merge" do
      with_db do |db|
        ia_seed_doctype(db, "tgt.Widget", "tgt")
        ia_seed_view(db, "tgt.Widget", "view")
        ia_seed_view(db, "tgt.Widget", "card")
        bundle = ia_bundle(document_views: {
          "srcd.Widget" => [{kind: "view", entry: archive_entry(
            %({"parent_doctype": "srcd.Widget", "kind": "view"}),
            %({"parent_id": "srcd.Widget"}),
          )}],
        })

        update_denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([rbac_perm("update", "core.DocType")]))
        update_denied.should be_a(Facet::ServiceError)
        update_denied.as(Facet::ServiceError).message.should eq("Forbidden — missing update on core.DocumentView")

        delete_denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([
            rbac_perm("update", "core.DocType"),
            rbac_perm("update", "core.DocumentView"),
          ]))
        delete_denied.should be_a(Facet::ServiceError)
        delete_denied.as(Facet::ServiceError).message.should eq("Forbidden — missing delete on core.DocumentView")

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([
            rbac_perm("update", "core.DocType"),
            rbac_perm("update", "core.DocumentView"),
            rbac_perm("delete", "core.DocumentView"),
          ]))
        allowed.should be_nil
      end
    end

    it "leaves the live view set untouched when the bundle carries no view section" do
      with_db do |db|
        ia_seed_doctype(db, "tgt.Widget", "tgt")
        ia_seed_view(db, "tgt.Widget", "card")
        bundle = ia_bundle

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([rbac_perm("update", "core.DocType")]))
        allowed.should be_nil
      end
    end
  end

  describe "collection views" do
    it "requires create on core.CollectionView for a fresh bundled general view" do
      with_db do |db|
        bundle = ia_bundle(collection_views: {
          "srcd.Widget" => [
            Facet::Domain::Portable::Archive::CollectionView.new(
              "board",
              archive_entry(
                %({"parent_doctype": "srcd.Widget", "name": "Board", "config": {}}),
                %({"parent_id": "srcd.Widget"}),
              ),
            ),
          ],
        })

        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "fresh", false,
          ia_auth([rbac_perm("create", "core.DocType")]))
        denied.should be_a(Facet::ServiceError)
        denied.as(Facet::ServiceError).message.should eq("Forbidden — missing create on core.CollectionView")

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "fresh", false,
          ia_auth([rbac_perm("create", "core.DocType"), rbac_perm("create", "core.CollectionView")]))
        allowed.should be_nil
      end
    end

    it "requires update on a matching general view on merge" do
      with_db do |db|
        ia_seed_doctype(db, "tgt.Widget", "tgt")
        Facet::Mutation::Client.create(
          db, "core", "CollectionView",
          doc_id: "tgt.Widget.board",
          content: %({"parent_doctype": "tgt.Widget", "name": "Board", "config": {}}),
          meta: %({"parent_id": "tgt.Widget"}),
          actioner_id: "system:test",
        )
        bundle = ia_bundle(collection_views: {
          "srcd.Widget" => [
            Facet::Domain::Portable::Archive::CollectionView.new(
              "board",
              archive_entry(
                %({"parent_doctype": "srcd.Widget", "name": "Board", "config": {}}),
                %({"parent_id": "srcd.Widget"}),
              ),
            ),
          ],
        })

        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([rbac_perm("update", "core.DocType")]))
        denied.should be_a(Facet::ServiceError)
        denied.as(Facet::ServiceError).message.should eq("Forbidden — missing update on core.CollectionView")

        allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "tgt", true,
          ia_auth([rbac_perm("update", "core.DocType"), rbac_perm("update", "core.CollectionView")]))
        allowed.should be_nil
      end
    end
  end

  describe "documents" do
    it "requires create on the target doctype for a missing document row" do
      with_db do |db|
        documents = {
          "srcd.Widget" => [
            Facet::Domain::Portable::Archive::DocumentEntry.new(
              "srcd.Widget.1",
              archive_entry(%({"name": "one"})),
            ),
          ],
        } of String => Array(Facet::Domain::Portable::Archive::DocumentEntry)

        denied = Facet::Domain::Portable::Import.documents_authorization_error(
          db, documents, {"srcd" => "tgt"}, ia_auth([] of Facet::RBAC::Permission),
        )
        error = expect_service_error(denied, 403)
        error.message.should eq("Forbidden — missing create on tgt.Widget")

        allowed = Facet::Domain::Portable::Import.documents_authorization_error(
          db, documents, {"srcd" => "tgt"}, ia_auth([rbac_perm("create", "tgt.Widget")]),
        )
        allowed.should be_nil
      end
    end

    it "requires a top-level caller to import the anonymous role" do
      with_db do |db|
        Facet::Mutation::Client.delete(db, "iam", "Roles", "iam.Roles.anonymous", actioner_id: "system:test")
        documents = {
          "iam.Roles" => [
            Facet::Domain::Portable::Archive::DocumentEntry.new(
              "iam.Roles.anonymous",
              archive_entry(%({"name": "anonymous", "level": 0, "permissions": []})),
            ),
          ],
        } of String => Array(Facet::Domain::Portable::Archive::DocumentEntry)

        denied = Facet::Domain::Portable::Import.documents_authorization_error(
          db, documents, {} of String => String,
          ia_auth([rbac_perm("create", "iam.Roles")], 30),
        )
        err = expect_service_error(denied, 403)
        err.message.should eq("Role authority refused this write")
        err.details.not_nil!.first.message.should contain("anonymous role")

        allowed = Facet::Domain::Portable::Import.documents_authorization_error(
          db, documents, {} of String => String,
          ia_auth([rbac_perm("create", "iam.Roles")], 100),
        )
        allowed.should be_nil
      end
    end

    it "skips a document row that already exists on the target" do
      with_db do |db|
        Facet::Mutation::Client.create(
          db, "tgt", "Widget",
          doc_id: "tgt.Widget.1",
          content: %({"name": "existing"}),
          actioner_id: "system:test",
        )
        documents = {
          "srcd.Widget" => [
            Facet::Domain::Portable::Archive::DocumentEntry.new(
              "srcd.Widget.1",
              archive_entry(%({"name": "one"})),
            ),
          ],
        } of String => Array(Facet::Domain::Portable::Archive::DocumentEntry)

        allowed = Facet::Domain::Portable::Import.documents_authorization_error(
          db, documents, {"srcd" => "tgt"}, ia_auth([] of Facet::RBAC::Permission),
        )
        allowed.should be_nil
      end
    end
  end

  describe "role templates" do
    it "requires the matching create or update permission on iam.RoleTemplate" do
      with_db do |db|
        template = Facet::Domain::Portable::Archive::RoleTemplateEntry.new(
          "ia_tpl",
          archive_entry(%({
            "name": "ia_tpl",
            "label": "Import Auth",
            "description": "template",
            "permissions": [{"action": "read", "on": "srcd.Widget"}],
            "visible_tags": {"*.*": ["default"]}
          })),
        )
        bundle = ia_bundle(role_templates: [template])

        create_denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", false,
          ia_auth([rbac_perm("create", "core.DocType")], level: 50))
        create_denied.should be_a(Facet::ServiceError)
        create_denied.as(Facet::ServiceError).message.should eq("Forbidden — missing create on iam.RoleTemplate")

        create_allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", false,
          ia_auth([
            rbac_perm("create", "core.DocType"),
            rbac_perm("create", "iam.RoleTemplate"),
            rbac_perm("read", "srcd.Widget"),
          ], level: 50))
        create_allowed.should be_nil

        Facet::Mutation::Client.create(
          db, "iam", "RoleTemplate",
          doc_id: "iam.RoleTemplate.ia_tpl",
          content: %({"name": "ia_tpl", "label": "Import Auth", "description": "template", "permissions": [{"action": "read", "on": "srcd.Widget"}], "visible_tags": {"*.*": ["default"]}}),
          meta: %({}),
          actioner_id: "system:test",
        )

        update_denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", false,
          ia_auth([rbac_perm("create", "core.DocType"), rbac_perm("create", "iam.RoleTemplate")], level: 50))
        update_denied.should be_a(Facet::ServiceError)
        update_denied.as(Facet::ServiceError).message.should eq("Forbidden — missing update on iam.RoleTemplate")

        update_allowed = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", false,
          ia_auth([
            rbac_perm("create", "core.DocType"),
            rbac_perm("update", "iam.RoleTemplate"),
          ], level: 50))
        update_allowed.should be_nil
      end
    end

    it "enforces the role-authority ceiling on a bundled template update" do
      with_db do |db|
        Facet::Mutation::Client.create(
          db, "iam", "RoleTemplate",
          doc_id: "iam.RoleTemplate.ia_ceiling_tpl",
          content: %({"name": "ia_ceiling_tpl", "label": "Ceiling", "description": "template", "permissions": [{"action": "read", "on": "srcd.Widget"}], "visible_tags": {"*.*": ["default"]}}),
          meta: %({}),
          actioner_id: "system:test",
        )
        Facet::Mutation::Client.create(
          db, "iam", "Roles",
          doc_id: "iam.Roles.ia_high_role",
          content: %({"name": "ia_high_role", "level": 80, "template_refs": ["ia_ceiling_tpl"]}),
          meta: %({"parent_id": "iam"}),
          actioner_id: "system",
        )
        bundle = ia_bundle(role_templates: [
          Facet::Domain::Portable::Archive::RoleTemplateEntry.new(
            "ia_ceiling_tpl",
            archive_entry(%({
              "name": "ia_ceiling_tpl",
              "label": "Ceiling",
              "description": "template v2",
              "permissions": [{"action": "read", "on": "srcd.Widget"}],
              "visible_tags": {"*.*": ["default"]}
            })),
          ),
        ])

        denied = Facet::Domain::Portable::Import.authorization_error(db, bundle, "srcd", false,
          ia_auth([
            rbac_perm("create", "core.DocType"),
            rbac_perm("update", "iam.RoleTemplate"),
          ], level: 10))
        error = expect_service_error(denied, 403)
        error.message.should eq("Role authority refused this write")
        error.details.not_nil!.map(&.message).join(" ").should contain("above the caller level")
      end
    end
  end
end
