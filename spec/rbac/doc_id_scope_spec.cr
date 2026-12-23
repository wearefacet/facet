# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/rbac"
require "../../src/mutation/client"
require "../../src/document"
require "../support/rbac_helper"

# The `$doc_id` reserved field token: a named-scope `where` field (and a
# context-set `select`/`where` field) that reads the row's own
# `projections.id`. Covers the SQL compilation, the single-row gate, the
# list path, and the context-set select projection.
#
# The fixture mirrors the seeded domain-editor scopes: a `core.Domain`-like
# row whose identity lives in the row id, not in content.
private def create_doc_id_fixture(db) : Nil
  Facet::Doctype::Seed.ensure_doctype(db, "core", "Domain")
  Facet::Doctype::Seed.ensure_doctype(db, "core", "DomainEditor")
  Facet::Doctype::Seed.ensure_doctype(db, "core", "DocType")

  # The context sets on the `core` domain document (the seed normally
  # carries them; re-create explicitly so the fixture is self-contained).
  core_content = Facet::Mutation::Client.fetch_content(db, "core", "Domain", "core")
  core_h = core_content.as_h
  core_h["context_sets"] = JSON.parse(
    <<-YAML
      {
        "editor_domains":       {"from": "DomainEditor", "select": "domain", "where": {"account": "$self"}},
        "editor_doctypes":      {"from": "DocType", "select": "$doc_id", "where": {"domain": "$editor_domains"}},
        "editor_draft_domains": {"from": "Domain", "select": "$doc_id", "where": {"$doc_id": "$editor_domains", "draft": "true"}}
      }
    YAML
  )
  Facet::Document::Update.call(db, "core", "Domain", "core", core_h.to_json, Facet::RBAC::AuthContext.system)

  # Two domains — one live, one draft — and one editor grant on each.
  Facet::Mutation::Client.create(db, "core", "Domain", doc_id: "live1", content: %({}), actioner_id: "system")
  Facet::Mutation::Client.create(db, "core", "Domain", doc_id: "_draft1", content: %({"draft": true}), actioner_id: "system")
  Facet::Mutation::Client.create(db, "core", "DomainEditor",
    doc_id: "de_live1_#{unique_suffix}",
    content: %({"account": "iam.Account.acc_1", "domain": "live1"}),
    actioner_id: "system",
  )
  Facet::Mutation::Client.create(db, "core", "DomainEditor",
    doc_id: "de_draft1_#{unique_suffix}",
    content: %({"account": "iam.Account.acc_1", "domain": "_draft1"}),
    actioner_id: "system",
  )
end

# Creates a domain with a `Client` doctype whose `$doc_id` scopes match
# a context set that selects a qualified reference (`{domain}.Client.{id}`)
# from `ClientUser.client`, plus rows whose ids are bare, qualified, and
# dotted (the `core.DocType` shape). Returns the domain name.
private def qdid_create_fixture(db) : String
  Facet::Doctype::Seed.ensure_doctype(db, "core", "Domain")
  domain = "qdid-#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..8].downcase}"
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: domain,
    content: %({"context_sets": {}}),
    actioner_id: "system",
  )

  user_defn = %({
    "doctype": "ClientUser", "domain": "#{domain}",
    "schema_version": 1, "aggregate_root": true,
    "search": "{{ title }}",
    "fields": {
      "title": {"type": "string"},
      "user": {"type": "string"},
      "client": {"type": "reference", "doctype": "#{domain}.Client"}
    }
  })
  Facet::Document::Create.call(db, "core", "DocType", user_defn, Facet::RBAC::AuthContext.system)
    .should be_a(Facet::Document::Create::Result)

  domain_content = Facet::Mutation::Client.fetch_content(db, "core", "Domain", domain)
  domain_h = domain_content.as_h
  domain_h["context_sets"] = JSON.parse(
    <<-JSON
      {
        "my_clients": {
          "from": "ClientUser",
          "select": "client",
          "where": {"user": "$self"}
        }
      }
    JSON
  )
  Facet::Document::Update.call(db, "core", "Domain", domain, domain_h.to_json, Facet::RBAC::AuthContext.system)
    .should be_a(Facet::Document::Update::Result)

  client_defn = %({
    "doctype": "Client", "domain": "#{domain}",
    "schema_version": 1, "aggregate_root": true,
    "search": "{{ title }}",
    "fields": {"title": {"type": "string"}},
    "scopes": {
      "mine": {"where": {"$doc_id": "$my_clients"}},
      "crm_deal": {"where": {"$doc_id": "crm.Deal"}},
      "not_client_bare": {"where": {"$doc_id__ne": "#{domain}.Client.client_bare"}}
    }
  })
  Facet::Document::Create.call(db, "core", "DocType", client_defn, Facet::RBAC::AuthContext.system)
    .should be_a(Facet::Document::Create::Result)

  Facet::Mutation::Client.create(db, domain, "Client", doc_id: "client_bare", content: %({"title": "bare"}), actioner_id: "system")
  Facet::Mutation::Client.create(db, domain, "Client", doc_id: "#{domain}.Client.imported1_id", content: %({"title": "imported"}), actioner_id: "system")
  Facet::Mutation::Client.create(db, domain, "Client", doc_id: "crm.Deal", content: %({"title": "deal"}), actioner_id: "system")
  Facet::Mutation::Client.create(db, domain, "Client", doc_id: "client_other", content: %({"title": "other"}), actioner_id: "system")

  Facet::Mutation::Client.create(db, domain, "ClientUser",
    doc_id: "cu_bare",
    content: %({"title": "cu", "user": "acc_1", "client": "#{domain}.Client.client_bare"}),
    actioner_id: "system",
  )
  Facet::Mutation::Client.create(db, domain, "ClientUser",
    doc_id: "cu_imported",
    content: %({"title": "cu", "user": "acc_1", "client": "#{domain}.Client.imported1_id"}),
    actioner_id: "system",
  )
  domain
end

private def qdid_ctx(domain : String, account_id : String, scope_name : String) : Facet::RBAC::AuthContext
  role = rbac_role([rbac_perm("read", "#{domain}.Client", ["$#{scope_name}"])])
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

# A role whose `read`/`update core.Domain` grants are scoped to
# `$domain_editor`.
private def doc_id_role_ctx(db, account_id : String) : Facet::RBAC::AuthContext
  role = Facet::RBAC::ActiveRole.new(
    role_id: "domain_editor",
    visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
    permissions: [
      Facet::RBAC::Permission.new(action: "update", domain: "core", path: ["Domain"], scope: ["$domain_editor"]),
      Facet::RBAC::Permission.new(action: "read", domain: "core", path: ["Domain"], scope: ["$domain_editor"]),
    ],
  )
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

private def doc_id_reset_scenario : Nil
  with_db do |db|
    db.exec("TRUNCATE #{SeededBaseline::TABLES.join(", ")} RESTART IDENTITY CASCADE")
  end
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

module Facet::RBAC
  describe "ScopePredicateSql $doc_id field expression" do
    it "compiles $doc_id to the row id and keeps content fields on content extraction" do

      # compiles the token to the row id column
      ScopePredicateSql.field_expr("$doc_id", "test").should eq("id")

      # keeps content fields on the content extraction
      ScopePredicateSql.field_expr("domain", "test").should eq("content->>'domain'")
    end
  end

  describe "$doc_id in named scopes (single-row gate)", tags: "db" do
    before_each do
      with_db do |db|
        create_doc_id_fixture(db)
      end
    end

    it "matches $doc_id context sets for single rows, outsiders and draft chains" do

      # matches when the row id is in the resolved context set
      with_db do |db|
        ctx = doc_id_role_ctx(db, "acc_1")
        WriteEnforcer.authorize_update(db, "core", "Domain", "live1", ctx)
          .should be_true
      end

      # does not match a row outside the context set
      doc_id_reset_scenario
      with_db do |db|
        create_doc_id_fixture(db)
      end
      with_db do |db|
        Facet::Mutation::Client.create(db, "core", "Domain", doc_id: "other", content: %({}), actioner_id: "system")
        ctx = doc_id_role_ctx(db, "acc_1")
        WriteEnforcer.authorize_update(db, "core", "Domain", "other", ctx)
          .should be_false
      end

      # resolves the draft subset through the chained context set
      doc_id_reset_scenario
      with_db do |db|
        create_doc_id_fixture(db)
      end
      with_db do |db|
        # The draft-scoped scope (delete) matches the draft, not the live
        # domain — the `draft: "true"` filter lives inside the
        # `editor_draft_domains` context set (SQL-only, text comparison).
        role = ActiveRole.new(
          role_id: "draft_discarder",
          visible_tags: ActiveRole::DEFAULT_VISIBLE_TAGS,
          permissions: [
            Permission.new(action: "delete", domain: "core", path: ["Domain"], scope: ["$domain_editor_draft"]),
          ],
        )
        ctx = AuthContext.authenticated("acc_1", role)
        WriteEnforcer.authorize_delete(db, "core", "Domain", "_draft1", ctx).should be_true
        WriteEnforcer.authorize_delete(db, "core", "Domain", "live1", ctx).should be_false
      end
    end
  end

  describe "$doc_id in named scopes (SQL list path)", tags: "db" do
    before_each do
      with_db do |db|
        create_doc_id_fixture(db)
      end
    end

    it "compiles $doc_id against projections.id for lists and fails closed without grants" do

      # compiles the token against projections.id for scoped lists
      with_db do |db|
        ctx = doc_id_role_ctx(db, "acc_1")
        clauses, _params = ReadEnforcer.list_where_clauses(db, "core", "Domain", ctx)
        clauses.size.should eq(1)
        clauses.first.should contain("id = ANY(")

        # The observable behaviour of the compiled clause: a scoped list
        # returns exactly the granted rows.
        listed = Facet::Document::List.call(
          db, "core", "Domain",
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
        )
        listed.should be_a(Facet::Document::List::Result)
        listed.as(Facet::Document::List::Result).items.map(&.id).sort!
          .should eq(["_draft1", "live1"])
      end

      # returns the fail-closed empty clause for a caller with no grants
      doc_id_reset_scenario
      with_db do |db|
        create_doc_id_fixture(db)
      end
      with_db do |db|
        role = ActiveRole.new(
          role_id: "outsider",
          visible_tags: ActiveRole::DEFAULT_VISIBLE_TAGS,
          permissions: [
            Permission.new(action: "update", domain: "core", path: ["Domain"], scope: ["$domain_editor"]),
          ],
        )
        ctx = AuthContext.authenticated("acc_nobody", role)
        clauses, params = ReadEnforcer.list_where_clauses(db, "core", "Domain", ctx)
        clauses.should eq(["1=0"])
        params.should be_empty
      end
    end
  end

  describe "$doc_id qualified identity forms", tags: "db" do
    it "matches bare, qualified, dotted and excluded $doc_id forms and fails closed on empty sets" do

      # matches a bare row id through a qualified context-set reference
      with_db do |db|
        domain = qdid_create_fixture(db)
        ctx = qdid_ctx(domain, "acc_1", "mine")

        listed = Facet::Document::List.call(
          db, domain, "Client",
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
        )
        listed.as(Facet::Document::List::Result).items.map(&.id).sort!
          .should eq(["client_bare", "#{domain}.Client.imported1_id"].sort!)

        expect_rbac_authorized(db, domain, "Client", "client_bare", ctx)
        expect_rbac_authorized(db, domain, "Client", "#{domain}.Client.imported1_id", ctx)
      end

      # keeps a qualified row id matching its exact value
      doc_id_reset_scenario
      with_db do |db|
        domain = qdid_create_fixture(db)
        ctx = qdid_ctx(domain, "acc_1", "mine")

        expect_rbac_authorized(db, domain, "Client", "#{domain}.Client.imported1_id", ctx)
        expect_rbac_denied(db, domain, "Client", "client_other", ctx)
      end

      # keeps a core.DocType-style dotted id matching a literal
      doc_id_reset_scenario
      with_db do |db|
        domain = qdid_create_fixture(db)
        ctx = qdid_ctx(domain, "acc_1", "crm_deal")

        listed = Facet::Document::List.call(
          db, domain, "Client",
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
        )
        listed.as(Facet::Document::List::Result).items.map(&.id).should eq(["crm.Deal"])
        expect_rbac_authorized(db, domain, "Client", "crm.Deal", ctx)
      end

      # excludes both forms under ne with a qualified literal
      doc_id_reset_scenario
      with_db do |db|
        domain = qdid_create_fixture(db)
        ctx = qdid_ctx(domain, "acc_1", "not_client_bare")

        expect_rbac_denied(db, domain, "Client", "client_bare", ctx)
        expect_rbac_authorized(db, domain, "Client", "#{domain}.Client.imported1_id", ctx)
      end

      # fails closed when the context set resolves empty
      doc_id_reset_scenario
      with_db do |db|
        domain = qdid_create_fixture(db)
        ctx = qdid_ctx(domain, "acc_nobody", "mine")

        listed = Facet::Document::List.call(
          db, domain, "Client",
          filters: {} of String => JSON::Any,
          sort: ["id"],
          page: 1,
          items_per_page: 100,
          auth_context: ctx,
        )
        listed.as(Facet::Document::List::Result).items.should be_empty
        expect_rbac_denied(db, domain, "Client", "client_bare", ctx)
      end
    end
  end

  describe "$doc_id in context-set select", tags: "db" do
    before_each do
      with_db do |db|
        create_doc_id_fixture(db)
      end
    end

    it "projects the row id into the resolved context set" do

      # projects the row id into the resolved set
      with_db do |db|
        # A doctype inside a granted domain — editor_doctypes selects the
        # qualified row ids of the granted domains' doctypes.
        result = Facet::Document::Create.call(
          db, "core", "DocType",
          %({"doctype": "Widget", "domain": "live1", "schema_version": 1, "fields": {}}),
          Facet::RBAC::AuthContext.system,
        )
        result.should be_a(Facet::Document::Create::Result)

        scope_context = ScopeContext.load(db, "acc_1")
        results = ContextResolver.resolve_for_domain(db, "core", scope_context)
        results["editor_domains"]?.try(&.sort!).should eq(["_draft1", "live1"])
        # editor_doctypes selects $doc_id over core.DocType rows — the
        # qualified ids of the granted domains' doctypes.
        results["editor_doctypes"]?.should eq(["live1.Widget"])
        # editor_draft_domains chains the root set through the draft filter.
        results["editor_draft_domains"]?.should eq(["_draft1"])
      end
    end
  end

  describe "authoring-time validation" do
    it "validates $doc_id eq/ne scopes and rejects unsupported operators", tags: "db" do

      # accepts $doc_id with eq in named scopes
      with_db do |db|
        create_doc_id_fixture(db)
        fetched = Doctype::DefinitionStore.fetch(db, "core.Domain")
        fetched.should_not be_nil
        definition = fetched.not_nil!
        domain_content = ContextResolver.fetch_domain_content(db, "core")
        domain_sets = ContextResolver.extract_context_sets(domain_content)

        errors = [] of ValidationError
        Validator.validate_named_scopes(definition, domain_sets, errors)
        errors.should be_empty
      end

      # rejects $doc_id with operators other than eq/ne
      doc_id_reset_scenario
      with_db do |db|
        create_doc_id_fixture(db)
        fetched = Doctype::DefinitionStore.fetch(db, "core.Domain")
        fetched.should_not be_nil
        definition = fetched.not_nil!
        domain_content = ContextResolver.fetch_domain_content(db, "core")
        domain_sets = ContextResolver.extract_context_sets(domain_content)

        named = Doctype::NamedScope.new(
          name: "bad_token_op",
          where: {"$doc_id__starts_with" => "_"} of String => String | Array(String),
        )
        definition_with_scope = definition.class.new(
          doctype: definition.doctype, domain: definition.domain,
          schema_version: definition.schema_version,
          fields: definition.fields, scopes: {"bad_token_op" => named},
        )
        errors = [] of ValidationError
        Validator.validate_named_scopes(definition_with_scope, domain_sets, errors)
        errors.should_not be_empty
        errors.first.message.should contain("eq/ne")
      end
    end

    it "validates $doc_id context-set where and select forms" do

      # rejects $doc_id in context-set where maps with other operators
      parsed = JSON.parse(
        %({"context_sets": {"bad": {"from": "Domain", "select": "$doc_id", "where": {"$doc_id__match": "_"}}}}),
      )
      sets = ContextResolver.extract_context_sets(parsed)
      errors = [] of ValidationError
      Validator.validate_context_set_definitions(parsed, "core", sets, errors)
      errors.should_not be_empty
      # The suffixed reserved token fails the SQL-safety gate (the raw key
      # is not a bare token); rejection — not the message layer — is the
      # contract here.
      errors.first.message.should contain("$doc_id__match")

      # accepts $doc_id in context-set select and where
      parsed = JSON.parse(
        %({"context_sets": {"ok": {"from": "Domain", "select": "$doc_id", "where": {"$doc_id": "$other"}}}}),
      )
      sets = ContextResolver.extract_context_sets(parsed)
      # Declare the dependency so the value-grammar check resolves it.
      sets["other"] = ContextSet.new(name: "other", from: "Domain", where: {"draft" => "true"} of String => String | Array(String), select_field: "id")
      errors = [] of ValidationError
      Validator.validate_context_set_definitions(parsed, "core", sets, errors)
      errors.should be_empty
    end
  end
end
