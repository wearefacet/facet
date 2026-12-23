# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/rbac"
require "../../src/mutation/client"
require "../../src/document"
require "../support/rbac_helper"

# App-scoped context for the metadata-gate specs: resolves the grants
# literal against the role exactly as token issuance does, then attaches
# the scope.
private def meta_app_ctx(grants_json : String, r : Facet::RBAC::ActiveRole) : Facet::RBAC::AuthContext
  content = JSON.parse(%({"grants": #{grants_json}}))
  app = Facet::RBAC::AppScope.from_content("app_meta", content)
  grant = Facet::RBAC::GrantResolver.resolve(app, r)
  Facet::RBAC::AuthContext.app_scoped("acc_meta", r, grant, "app_meta")
end

private def setup_read_enforcer_db
  with_db do |db|
    ensure_domain(db, "crm")
    create_rbac_project_doctype(db)
  end
end

# Reproduce the per-example DB and auth reset between inline DB cases.
private def reset_read_enforcer_db
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
  setup_read_enforcer_db
end

# ── Specs ────────────────────────────────────────────────────────────

module Facet::RBAC
  describe ReadEnforcer do
    # ── authorized? (single-doc read) ─────────────────────────────────────

    describe ".authorized?", tags: "db" do
      before_each do
        setup_read_enforcer_db
      end

      it "allows system bypass" do
        with_db do |db|
          doc_id = create_rbac_test_doc(db, "crm", "Project")
          expect_rbac_authorized(db, "crm", "Project", doc_id, AuthContext.system)
        end
      end

      it "denies when role has no matching permissions" do
        with_db do |db|
          create_role_projection(db, "no_perms")
          create_account_projection(db, "account_no_perms", ["no_perms"])
          doc_id = create_rbac_test_doc(db, "crm", "Project")

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "no_perms")
          )
          ctx = AuthContext.authenticated("account_no_perms", role)
          expect_rbac_denied(db, "crm", "Project", doc_id, ctx)
        end
      end

      it "allows when role has an unrestricted read permission" do
        with_db do |db|
          create_role_projection(db, "unscoped_reader", [
            permission_json("read", "crm.Project"),
          ])
          create_account_projection(db, "reader_1", ["unscoped_reader"])
          doc_id = create_rbac_test_doc(db, "crm", "Project")

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "unscoped_reader")
          )
          ctx = AuthContext.authenticated("reader_1", role)
          expect_rbac_authorized(db, "crm", "Project", doc_id, ctx)
        end
      end

      it "evaluates $self named-scope cases" do
        with_db do |db|
          # allows when the named scope's $self predicate matches
          create_role_projection(db, "mine_reader", [
            permission_json("read", "crm.Project", "$mine"),
          ])
          create_account_projection(db, "account_owns", ["mine_reader"])
          account_id = "account_owns"
          doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "iam.Account.#{account_id}"})

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_reader")
          )
          ctx = AuthContext.authenticated(account_id, role)
          expect_rbac_authorized(db, "crm", "Project", doc_id, ctx)
          # allows when the named scope's $self predicate matches the bare account id
          reset_read_enforcer_db
          # A plain string owner field stores the bare id (the documented
          # `ctx.root.owner_id = ctx.actor.id` create-hook recipe). The
          # `$mine` scope must match it like the qualified reference form.
          create_role_projection(db, "mine_reader_bare", [
            permission_json("read", "crm.Project", "$mine"),
          ])
          account_id = "account_owns_bare"
          create_account_projection(db, account_id, ["mine_reader_bare"])
          doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => account_id})

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_reader_bare")
          )
          ctx = AuthContext.authenticated(account_id, role)
          expect_rbac_authorized(db, "crm", "Project", doc_id, ctx)
          # denies when the named scope's $self predicate does not match
          reset_read_enforcer_db
          create_role_projection(db, "mine_reader", [
            permission_json("read", "crm.Project", "$mine"),
          ])
          create_account_projection(db, "not_owner", ["mine_reader"])
          doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "someone_else"})

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_reader")
          )
          ctx = AuthContext.authenticated("not_owner", role)
          expect_rbac_denied(db, "crm", "Project", doc_id, ctx)
        end
      end

      it "evaluates literal named-scope cases" do
        with_db do |db|
          # allows with a literal named scope match
          create_role_projection(db, "dept_reader", [
            permission_json("read", "crm.Project", "$engineering"),
          ])
          create_account_projection(db, "eng_account", ["dept_reader"])
          doc_id = create_rbac_test_doc(db, "crm", "Project", {"department" => "engineering"})

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "dept_reader")
          )
          ctx = AuthContext.authenticated("eng_account", role)
          expect_rbac_authorized(db, "crm", "Project", doc_id, ctx)
          # denies with a literal named scope mismatch
          reset_read_enforcer_db
          create_role_projection(db, "dept_reader", [
            permission_json("read", "crm.Project", "$engineering"),
          ])
          create_account_projection(db, "mrk_account", ["dept_reader"])
          doc_id = create_rbac_test_doc(db, "crm", "Project", {"department" => "marketing"})

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "dept_reader")
          )
          ctx = AuthContext.authenticated("mrk_account", role)
          expect_rbac_denied(db, "crm", "Project", doc_id, ctx)
        end
      end

      it "fails closed when the named scope is not declared on the doctype" do
        with_db do |db|
          create_role_projection(db, "ghost_reader", [
            permission_json("read", "crm.Project", "$ghost"),
          ])
          create_account_projection(db, "ghost_account", ["ghost_reader"])
          doc_id = create_rbac_test_doc(db, "crm", "Project")

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "ghost_reader")
          )
          ctx = AuthContext.authenticated("ghost_account", role)
          expect_rbac_denied(db, "crm", "Project", doc_id, ctx)
        end
      end

      # ── multi-alias OR semantics ─────────────────────────────────────────────

      it "evaluates multi-scope row cases" do
        with_db do |db|
          # matches when ANY alias in a multi-scope permission matches (OR) / $mine row
          create_role_projection(db, "mine_or_global_reader", [
            permission_json("read", "crm.Project", ["$mine", "$global"]),
          ])
          create_account_projection(db, "mine_account", ["mine_or_global_reader"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_or_global_reader")
          )
          ctx = AuthContext.authenticated("mine_account", role)
          # $mine matches — user owns the doc.
          mine_doc = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "iam.Account.mine_account"})
          expect_rbac_authorized(db, "crm", "Project", mine_doc, ctx)
          # matches when ANY alias in a multi-scope permission matches (OR) / $global row
          # $global matches — owner_id is absent on the projection.
          global_doc = create_rbac_test_doc(db, "crm", "Project")
          expect_rbac_authorized(db, "crm", "Project", global_doc, ctx)
          # denies when NONE of the aliases in a multi-scope permission match
          reset_read_enforcer_db
          create_role_projection(db, "mine_or_global_reader", [
            permission_json("read", "crm.Project", ["$mine", "$global"]),
          ])
          create_account_projection(db, "other_account", ["mine_or_global_reader"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_or_global_reader")
          )
          ctx = AuthContext.authenticated("other_account", role)
          # Owned by someone else — neither $mine nor $global matches.
          someone_elses = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "someone_else"})
          expect_rbac_denied(db, "crm", "Project", someone_elses, ctx)
        end
      end

      it "fails closed when ANY alias in a multi-scope permission is undeclared" do
        with_db do |db|
          create_role_projection(db, "mine_or_ghost_reader", [
            permission_json("read", "crm.Project", ["$mine", "$ghost"]),
          ])
          create_account_projection(db, "ghost_combo_account", ["mine_or_ghost_reader"])
          doc_id = create_rbac_test_doc(db, "crm", "Project", {"owner_id" => "ghost_combo_account"})

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_or_ghost_reader")
          )
          ctx = AuthContext.authenticated("ghost_combo_account", role)
          expect_rbac_denied(db, "crm", "Project", doc_id, ctx)
        end
      end
    end

    # ── list_where_clauses ────────────────────────────────────────────────

    describe ".list_where_clauses", tags: "db" do
      before_each do
        setup_read_enforcer_db
      end

      it "returns empty restrictions for system bypass" do
        with_db do |db|
          clauses, params = ReadEnforcer.list_where_clauses(db, "crm", "Project", AuthContext.system)
          clauses.should be_empty
          params.should be_empty
        end
      end

      it "returns 1=0 when no matching permissions" do
        with_db do |db|
          create_role_projection(db, "no_access")
          create_account_projection(db, "blocked", ["no_access"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "no_access")
          )
          ctx = AuthContext.authenticated("blocked", role)
          clauses, _params = ReadEnforcer.list_where_clauses(db, "crm", "Project", ctx)
          clauses.should eq(["1=0"])
        end
      end

      it "returns empty restrictions for unrestricted read permission" do
        with_db do |db|
          create_role_projection(db, "full_access", [
            permission_json("read", "crm.Project"),
          ])
          create_account_projection(db, "admin", ["full_access"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "full_access")
          )
          ctx = AuthContext.authenticated("admin", role)
          clauses, _params = ReadEnforcer.list_where_clauses(db, "crm", "Project", ctx)
          clauses.should be_empty
        end
      end

      it "emits typed scope parameters" do
        with_db do |db|
          # injects $self from the named scope as SQL parameters (both principal forms)
          create_role_projection(db, "mine_list", [
            permission_json("read", "crm.Project", "$mine"),
          ])
          account_id = "mine_list_account"
          create_account_projection(db, account_id, ["mine_list"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_list")
          )
          ctx = AuthContext.authenticated(account_id, role)
          clauses, params = ReadEnforcer.list_where_clauses(db, "crm", "Project", ctx)
          clauses.size.should eq(1)
          clauses.first.should contain("owner_id")
          clauses.first.should contain("$1")
          # `$self` binds both accepted principal forms: the bare id (what
          # a plain string owner field stores) and the qualified reference
          # form (what a reference field targeting `iam.Account` stores).
          params.should eq([account_id, RBAC.qualify_principal(account_id)])
          # injects a literal named scope value as a SQL parameter
          reset_read_enforcer_db
          create_role_projection(db, "dept_list", [
            permission_json("read", "crm.Project", "$engineering"),
          ])
          create_account_projection(db, "eng_list", ["dept_list"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "dept_list")
          )
          ctx = AuthContext.authenticated("eng_list", role)
          clauses, params = ReadEnforcer.list_where_clauses(db, "crm", "Project", ctx)
          clauses.size.should eq(1)
          clauses.first.should contain("department")
          clauses.first.should contain("$1")
          params.should eq(["engineering"])
        end
      end

      it "fails closed with 1=0 when the named scope is undeclared" do
        with_db do |db|
          create_role_projection(db, "ghost_list", [
            permission_json("read", "crm.Project", "$ghost"),
          ])
          create_account_projection(db, "ghost_list_account", ["ghost_list"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "ghost_list")
          )
          ctx = AuthContext.authenticated("ghost_list_account", role)
          clauses, _params = ReadEnforcer.list_where_clauses(db, "crm", "Project", ctx)
          # A single failed-scope clause is parenthesised when OR-combined.
          clauses.should eq(["(1=0)"])
        end
      end

      it "emits a parenthesised OR group for a multi-scope permission" do
        with_db do |db|
          create_role_projection(db, "mine_or_global_list", [
            permission_json("read", "crm.Project", ["$mine", "$global"]),
          ])
          account_id = "mine_or_global_list_account"
          create_account_projection(db, account_id, ["mine_or_global_list"])

          role = ActiveRole.from_projection_content(
            Mutation::Client.fetch_content(db, "iam", "Role", "mine_or_global_list")
          )
          ctx = AuthContext.authenticated(account_id, role)
          clauses, params = ReadEnforcer.list_where_clauses(db, "crm", "Project", ctx)
          # One outer clause wrapping the per-permission OR group.
          clauses.size.should eq(1)
          sql = clauses.first
          # The SQL contains both a $self equality and an IS NULL, joined by OR
          # inside the per-permission group, then wrapped by list_where_clauses.
          sql.should contain("owner_id")
          sql.should contain("IS NULL")
          sql.should contain(" OR ")
          # `$self` binds both accepted principal forms: the bare id (what
          # a plain string owner field stores) and the qualified reference
          # form (what a reference field targeting `iam.Account` stores).
          params.should eq([account_id, RBAC.qualify_principal(account_id)])
        end
      end
    end

    # ── structural metadata gate (B-86) ─────────────────────────────────────

    describe ".list_where_clauses — structural metadata", tags: "db" do
      before_each do
        setup_read_enforcer_db
      end

      it "serves the definitions the caller holds grants on (no core.DocType line)" do
        with_db do |db|
          ctx = AuthContext.authenticated("acc_meta", rbac_role([
            rbac_perm("read", "iam.Account"),
            rbac_perm("create", "iam.Account"),
            rbac_perm("update", "iam.Account"),
            rbac_perm("delete", "iam.Account"),
            rbac_perm("read", "iam.Roles"),
            rbac_perm("read", "iam.LoginEvent"),
          ]))
          clauses, params = ReadEnforcer.list_where_clauses(db, "core", "DocType", ctx)
          clauses.size.should eq(1)
          clauses.first.should contain("id = $1")
          clauses.first.should contain("id = $2")
          clauses.first.should contain("id = $3")
          # The four iam.Account lines dedupe to one definition id.
          params.should eq(["iam.Account", "iam.Roles", "iam.LoginEvent"])
        end
      end

      it "returns no restriction for a wildcard read role" do
        with_db do |db|
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "*.*")]))
          clauses, params = ReadEnforcer.list_where_clauses(db, "core", "DocType", ctx)
          clauses.should be_empty
          params.should be_empty
        end
      end

      it "checks domain-wide clauses" do
        with_db do |db|
          # subtracts two-segment except entries on a domain-wide line
          perm = Permission.new(
            action: "read", domain: "iam", path: [] of String,
            except: ["iam.Roles", "iam.LoginEvent.Sub"],
          )
          ctx = AuthContext.authenticated("acc_meta", rbac_role([perm]))
          clauses, params = ReadEnforcer.list_where_clauses(db, "core", "DocType", ctx)
          clauses.size.should eq(1)
          clauses.first.should contain("split_part(id, '.', 1) = $1")
          clauses.first.should contain("id != $2")
          # A deeper entry targets child rows of a doctype, never the
          # definition itself.
          clauses.first.should_not contain("LoginEvent.Sub")
          params.should eq(["iam", "iam.Roles"])
          # expands a domain-wide line to the whole domain
          reset_read_enforcer_db
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam")]))
          clauses, params = ReadEnforcer.list_where_clauses(db, "core", "DocType", ctx)
          clauses.size.should eq(1)
          clauses.first.should contain("split_part(id, '.', 1) = $1")
          params.should eq(["iam"])
        end
      end

      it "serves the domains the caller holds grants inside" do
        with_db do |db|
          ctx = AuthContext.authenticated("acc_meta", rbac_role([
            rbac_perm("read", "iam.Account"),
            rbac_perm("create", "iam.Roles"),
          ]))
          clauses, params = ReadEnforcer.list_where_clauses(db, "core", "Domain", ctx)
          clauses.size.should eq(1)
          clauses.first.should contain("id = $1")
          params.should eq(["iam"])
        end
      end

      it "checks fail-closed metadata clauses" do
        with_db do |db|
          # returns 1=0 for a nested-path-only role (no definition reach) / DocType
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "hr.Employee.Comment")]))
          clauses, _params = ReadEnforcer.list_where_clauses(db, "core", "DocType", ctx)
          clauses.should eq(["1=0"])
          # returns 1=0 for a caller with no grants / DocType
          reset_read_enforcer_db
          ctx = AuthContext.authenticated("acc_meta", rbac_role([] of Permission))
          clauses, _params = ReadEnforcer.list_where_clauses(db, "core", "DocType", ctx)
          clauses.should eq(["1=0"])
          # returns 1=0 for a caller with no grants / Domain
          clauses, _params = ReadEnforcer.list_where_clauses(db, "core", "Domain", ctx)
          clauses.should eq(["1=0"])
        end
      end
    end

    describe ".authorized? — structural metadata", tags: "db" do
      before_each do
        setup_read_enforcer_db
      end

      it "checks metadata row cases" do
        with_db do |db|
          # reads a granted definition without a core.DocType read line / core.DocType/iam.Account
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
          expect_rbac_authorized(db, "core", "DocType", "iam.Account", ctx)
          # denies an ungranted definition (non-disclosing) / core.DocType/iam.Roles
          reset_read_enforcer_db
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
          expect_rbac_denied(db, "core", "DocType", "iam.Roles", ctx)
          # honours except carve-outs on the single read / core.DocType/iam.Account
          reset_read_enforcer_db
          perm = Permission.new(
            action: "read", domain: "iam", path: [] of String,
            except: ["iam.Roles"],
          )
          ctx = AuthContext.authenticated("acc_meta", rbac_role([perm]))
          expect_rbac_authorized(db, "core", "DocType", "iam.Account", ctx)
          # honours except carve-outs on the single read / core.DocType/iam.Roles
          expect_rbac_denied(db, "core", "DocType", "iam.Roles", ctx)
          # reads a domain row the caller holds grants inside / core.Domain/iam
          reset_read_enforcer_db
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
          expect_rbac_authorized(db, "core", "Domain", "iam", ctx)
          # reads a domain row the caller holds grants inside / core.Domain/crm
          expect_rbac_denied(db, "core", "Domain", "crm", ctx)
        end
      end

      it "does not expose the parent definition for a nested-path grant" do
        with_db do |db|
          ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "hr.Employee.Comment")]))
          expect_rbac_denied(db, "core", "DocType", "hr.Employee", ctx)
        end
      end
    end

    describe ".read_denied? — structural metadata" do
      it "mirrors the list gate for the structural doctypes" do
        ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
        ReadEnforcer.read_denied?("core", "DocType", ctx).should be_false
        ReadEnforcer.read_denied?("core", "Domain", ctx).should be_false
        ReadEnforcer.read_denied?("crm", "Project", ctx).should be_true
      end
    end

    # ── mask_content ──────────────────────────────────────────────────────

    describe ".mask_content" do
      it "checks visibility cases" do
        # returns content unchanged for system principal
        content = JSON.parse(%({"name": "alice", "ssn": "123-45-6789"}))
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Person", domain: "hr", schema_version: 1,
          fields: {
            "name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string")),
            "ssn"  => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"), tags: ["confidential"]),
          },
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
        )
        masked = ReadEnforcer.mask_content(content, AuthContext.system, defn)
        masked.should eq(content)
        # hides fields tagged with tags not in visible_tags
        content = JSON.parse(%({"name": "alice", "ssn": "123-45-6789"}))
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Person", domain: "hr", schema_version: 1,
          fields: {
            "name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string")),
            "ssn"  => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"), tags: ["confidential"]),
          },
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
        )
        role = ActiveRole.new(
          role_id: "basic",
          visible_tags: Set{"default"},
          permissions: [] of Permission
        )
        ctx = AuthContext.authenticated("user", role)
        masked = ReadEnforcer.mask_content(content, ctx, defn)
        masked["name"]?.should eq(JSON.parse(%("alice")))
        masked["ssn"]?.should be_nil
        # shows all fields with wildcard tags
        content = JSON.parse(%({"name": "alice", "ssn": "123-45-6789"}))
        defn = Doctype::DoctypeDefinition.new(
          doctype: "Person", domain: "hr", schema_version: 1,
          fields: {
            "name" => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string")),
            "ssn"  => Doctype::FieldDefinition.new(type: Doctype::FieldType.parse("string"), tags: ["confidential"]),
          },
          children: {} of String => Facet::Doctype::ChildrenDefinition,
          actions: {} of String => Facet::Doctype::ActionDefinition,
        )
        role = ActiveRole.new(
          role_id: "admin",
          visible_tags: Set{"*"},
          permissions: [] of Permission
        )
        ctx = AuthContext.authenticated("admin_account", role)
        masked = ReadEnforcer.mask_content(content, ctx, defn)
        masked.should eq(content)
      end
    end
  end

  # Direct unit coverage for the module itself. A wildcard-domain line can
  # never reach MetadataGate through `ReadEnforcer` (it matches the generic
  # gate on `core.DocType`, which stays `Allowed`/`Scoped`), so those shapes
  # are exercised here against the module's own contract.
  describe MetadataGate do
    describe ".list_clause" do
      it "checks exact clause cases" do
        # returns no restriction for a wildcard-domain read line / DocType
        ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "*.*")]))
        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.should be_empty
        params.should be_empty
        # returns no restriction for a wildcard-domain read line / Domain
        clauses, params = MetadataGate.list_clause("Domain", ctx, 1)
        clauses.should be_empty
        params.should be_empty
        # dedupes repeated single-segment lines
        ctx = AuthContext.authenticated("acc_meta", rbac_role([
          rbac_perm("read", "iam.Account"),
          rbac_perm("update", "iam.Account"),
        ]))
        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.size.should eq(1)
        clauses.first.should eq("(id = $1)")
        params.should eq(["iam.Account"])
        # starts placeholders at start_idx
        ctx = AuthContext.authenticated("acc_meta", rbac_role([
          rbac_perm("read", "iam.Account"),
          rbac_perm("read", "iam.Roles"),
        ]))
        clauses, params = MetadataGate.list_clause("DocType", ctx, 7)
        clauses.first.should eq("(id = $7 OR id = $8)")
        params.should eq(["iam.Account", "iam.Roles"])
      end

      it "subtracts two-segment except entries for a wildcard-domain line" do
        perm = Permission.new(
          action: "read", domain: "*", path: ["*"],
          except: ["core.SystemSettings", "iam.OIDCProvider", "core.Webhook.Comment"],
        )
        ctx = AuthContext.authenticated("acc_meta", rbac_role([perm]))
        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.size.should eq(1)
        clauses.first.should contain("id != $1")
        clauses.first.should contain("id != $2")
        # A deeper entry targets child rows of a doctype, never the
        # definition itself.
        clauses.first.should_not contain("Webhook.Comment")
        params.should eq(["core.SystemSettings", "iam.OIDCProvider"])
      end
    end

    describe ".row_readable?" do
      it "checks row cases" do
        # honours except carve-outs for a wildcard-domain line / iam.Account
        perm = Permission.new(
          action: "read", domain: "*", path: ["*"],
          except: ["core.SystemSettings"],
        )
        ctx = AuthContext.authenticated("acc_meta", rbac_role([perm]))
        MetadataGate.row_readable?("DocType", "iam.Account", ctx).should be_true
        # honours except carve-outs for a wildcard-domain line / core.SystemSettings
        MetadataGate.row_readable?("DocType", "core.SystemSettings", ctx).should be_false
        # rejects a malformed definition id / nodot
        ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
        MetadataGate.row_readable?("DocType", "nodot", ctx).should be_false
        # rejects a malformed definition id / empty id
        MetadataGate.row_readable?("DocType", "", ctx).should be_false
        # rejects an empty domain id
        ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
        MetadataGate.row_readable?("Domain", "", ctx).should be_false
      end
    end

    describe ".collection_reachable?" do
      it "checks collection cases" do
        # answers true when any definition is reachable / DocType
        ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "iam.Account")]))
        MetadataGate.collection_reachable?("DocType", ctx).should be_true
        # answers true when any definition is reachable / Domain
        MetadataGate.collection_reachable?("Domain", ctx).should be_true
        # answers false for a nested-path-only role
        ctx = AuthContext.authenticated("acc_meta", rbac_role([rbac_perm("read", "hr.Employee.Comment")]))
        MetadataGate.collection_reachable?("DocType", ctx).should be_false
      end
    end

    # App-scoped callers answer from the effective scope: the entries
    # become synthetic role-shaped lines, so the user's role (admin below)
    # cannot widen the answer past the grant surface.
    describe ".list_clause (app-scoped)" do
      it "checks exact grant cases" do
        # serves only the granted doctype — an admin role cannot widen it / DocType
        r = rbac_role([rbac_perm("read", "*.*")])
        ctx = meta_app_ctx(%([{"target": "crm.Contact", "actions": [{"name": "read", "required": true}]}]), r)

        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.first.should eq("(id = $1)")
        params.should eq(["crm.Contact"])
        # serves only the granted doctype — an admin role cannot widen it / Domain
        clauses, params = MetadataGate.list_clause("Domain", ctx, 1)
        clauses.first.should eq("(id = $1)")
        params.should eq(["crm"])
        # unlocks nothing for a grant on the structural doctype itself
        r = rbac_role([rbac_perm("read", "*.*")])
        ctx = meta_app_ctx(%([{"target": "core.DocType", "actions": [{"name": "read", "required": true}]}]), r)
        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.should eq(["1=0"])
        params.should be_empty
        # fails closed on an empty effective scope
        r = rbac_role([rbac_perm("read", "*.*")])
        ctx = meta_app_ctx(%([]), r)
        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.should eq(["1=0"])
        params.should be_empty
      end

      it "carves a wildcard entry's folded excepts out of the domain-wide clause" do
        perm = Permission.new(
          action: "read", domain: "*", path: ["*"],
          except: ["crm.Secret", "hr.Employee"],
        )
        r = rbac_role([perm])
        ctx = meta_app_ctx(%([{"target": "crm.*", "actions": [{"name": "read", "required": true}]}]), r)
        clauses, params = MetadataGate.list_clause("DocType", ctx, 1)
        clauses.first.should contain("split_part(id, '.', 1) = $1")
        clauses.first.should contain("id != $2")
        params.should eq(["crm", "crm.Secret"])
      end
    end

    describe ".row_readable? (app-scoped)" do
      it "checks app row cases" do
        # serves granted rows and refuses the rest / DocType / crm.Contact
        r = rbac_role([rbac_perm("read", "*.*")])
        ctx = meta_app_ctx(%([{"target": "crm.Contact", "actions": [{"name": "read", "required": true}]}]), r)
        MetadataGate.row_readable?("DocType", "crm.Contact", ctx).should be_true
        # serves granted rows and refuses the rest / DocType / hr.Employee
        MetadataGate.row_readable?("DocType", "hr.Employee", ctx).should be_false
        # serves granted rows and refuses the rest / Domain / crm
        MetadataGate.row_readable?("Domain", "crm", ctx).should be_true
        # serves granted rows and refuses the rest / Domain / hr
        MetadataGate.row_readable?("Domain", "hr", ctx).should be_false
        # respects the folded except carve-out / DocType / crm.Secret
        perm = Permission.new(
          action: "read", domain: "*", path: ["*"],
          except: ["crm.Secret"],
        )
        r = rbac_role([perm])
        ctx = meta_app_ctx(%([{"target": "crm.Contact", "actions": [{"name": "read", "required": true}]}]), r)
        MetadataGate.row_readable?("DocType", "crm.Secret", ctx).should be_false
      end
    end

    describe ".collection_reachable? (app-scoped)" do
      it "checks app collection cases" do
        # answers false for a named-action-only grant / named-action-only
        r = rbac_role([rbac_perm("approve", "crm.Contact")])
        ctx = meta_app_ctx(%([{"target": "crm.Contact", "actions": [{"name": "approve", "required": true}]}]), r)
        MetadataGate.collection_reachable?("DocType", ctx).should be_false
        # answers true for a reserved-action entry and false for a nested-only grant / reserved-action
        r = rbac_role([rbac_perm("read", "crm.Contact")])
        ctx = meta_app_ctx(%([{"target": "crm.Contact", "actions": [{"name": "read", "required": true}]}]), r)
        MetadataGate.collection_reachable?("DocType", ctx).should be_true
        # answers true for a reserved-action entry and false for a nested-only grant / nested-only
        nested = rbac_role([rbac_perm("read", "crm.Contact.Comment")])
        nested_ctx = meta_app_ctx(%([{"target": "crm.Contact.Comment", "actions": [{"name": "read", "required": true}]}]), nested)
        MetadataGate.collection_reachable?("DocType", nested_ctx).should be_false
      end
    end

    describe ".definition_child_readable? (app-scoped)" do
      it "serves the configuration of a granted doctype without a core grant" do
        r = rbac_role([rbac_perm("read", "crm.Contact")])
        ctx = meta_app_ctx(%([{"target": "crm.Contact", "actions": [{"name": "read", "required": true}]}]), r)
        MetadataGate.definition_child_readable?(["DocType", "CollectionView"], "crm.Contact", ctx).should be_true
        MetadataGate.definition_child_readable?(["DocType", "DocumentView"], "hr.Employee", ctx).should be_false
      end
    end
  end
end
