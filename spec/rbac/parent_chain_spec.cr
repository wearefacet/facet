# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/rbac"
require "../../src/mutation/client"
require "../../src/document"
require "../support/rbac_helper"

# The parent-chain rule for document children.
#
# A child (`member_of`) is always reached through its parent. Each level of
# the composition path must carry its own line, and each level's scope is
# evaluated against that level's row. The flat child route is a convenience:
# it needs the child line and narrows rows by the parent chain.
#
# Fixture: `Order` (aggregate root, `owner` field) → `Line` (child). Two
# orders owned by different accounts, one line under each.
private def chain_domain(db) : String
  Facet::Doctype::Seed.ensure_doctype(db, "core", "Domain")
  domain = "chain-#{Facet::Util::ScriptHelpers.ulid.tr("-", "")[0..8].downcase}"
  Facet::Mutation::Client.create(db, "core", "Domain", doc_id: domain, content: %({"context_sets": {}}), actioner_id: "system")

  order = %({
    "doctype": "Order", "domain": "#{domain}", "schema_version": 1,
    "aggregate_root": true, "search": "{{ title }}",
    "fields": {"title": {"type": "string"}, "owner": {"type": "string"}},
    "scopes": {"mine": {"where": {"owner": "$self"}}, "other": {"where": {"owner": "acc_2"}}},
    "children": {"lines": {"doctype": "Line", "collection": true}}
  })
  Facet::Document::Create.call(db, "core", "DocType", order, Facet::RBAC::AuthContext.system)
  line = %({
    "doctype": "Line", "domain": "#{domain}", "schema_version": 1,
    "aggregate_root": false, "member_of": "Order", "search": "{{ title }}",
    "fields": {"title": {"type": "string"}}
  })
  Facet::Document::Create.call(db, "core", "DocType", line, Facet::RBAC::AuthContext.system)

  Facet::Mutation::Client.create(db, domain, "Order", doc_id: "o_a", content: %({"title": "A", "owner": "acc_1"}), actioner_id: "system")
  Facet::Mutation::Client.create(db, domain, "Order", doc_id: "o_b", content: %({"title": "B", "owner": "acc_2"}), actioner_id: "system")
  Facet::Mutation::Client.create(db, domain, "Line", doc_id: "l_a", content: %({"title": "la"}), meta: %({"parent_id": "o_a"}), actioner_id: "system")
  Facet::Mutation::Client.create(db, domain, "Line", doc_id: "l_b", content: %({"title": "lb"}), meta: %({"parent_id": "o_b"}), actioner_id: "system")
  domain
end

# Re-establishes the per-example database and cache contract between
# inlined scenarios.
private def reset_parent_chain_scenario! : Nil
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

module Facet::RBAC
  describe "document child parent chain", tags: "db" do
    it "enforces parent-chain read/write rules across scopes and bare-domain lines" do
      # requires a line on every level — parent-only is a class-level denial
      with_db do |db|
        domain = chain_domain(db)
        ctx = AuthContext.authenticated("acc_1", rbac_role([rbac_perm("read", "#{domain}.Order")]))
        ReadEnforcer.read_denied?(domain, "Line", ctx).should be_true
        ReadEnforcer.list_denied?(domain, "Line", ctx).should be_true
      end

      reset_parent_chain_scenario!

      # treats a child-only line as row-level: no readable parent means no rows
      with_db do |db|
        domain = chain_domain(db)
        # The flat route's class gate checks the bare child path, so a child
        # line passes it. The parent chain then narrows every row away because
        # the caller holds no parent line — a row-level denial, not a 403.
        ctx = AuthContext.authenticated("acc_1", rbac_role([rbac_perm("read", "#{domain}.Line")]))
        ReadEnforcer.read_denied?(domain, "Line", ctx).should be_false
        expect_rbac_denied(db, domain, "Line", "l_a", ctx)
        listed = Facet::Document::List.call(db, domain, "Line", auth_context: ctx).as(Facet::Document::List::Result)
        listed.items.should be_empty
      end

      reset_parent_chain_scenario!

      # admits a child under a readable parent, and denies one under a non-readable parent
      with_db do |db|
        domain = chain_domain(db)
        ctx = AuthContext.authenticated("acc_1", rbac_role([
          rbac_perm("read", "#{domain}.Order", ["$mine"]),
          rbac_perm("read", "#{domain}.Line"),
        ]))
        expect_rbac_authorized(db, domain, "Line", "l_a", ctx)
        expect_rbac_denied(db, domain, "Line", "l_b", ctx)
      end

      reset_parent_chain_scenario!

      # narrows the flat child list by the parent chain
      with_db do |db|
        domain = chain_domain(db)
        ctx = AuthContext.authenticated("acc_1", rbac_role([
          rbac_perm("read", "#{domain}.Order", ["$mine"]),
          rbac_perm("read", "#{domain}.Line"),
        ]))
        listed = Facet::Document::List.call(db, domain, "Line", auth_context: ctx).as(Facet::Document::List::Result)
        listed.items.map(&.id).sort!.should eq(["l_a"])
      end

      reset_parent_chain_scenario!

      # ORs the parent's scoped read lines — either line admits the child
      with_db do |db|
        domain = chain_domain(db)
        # Two scoped read lines on the parent — `$mine` (owner acc_1) and
        # `$other` (owner acc_2) — must OR, not AND. o_a satisfies `$mine` and
        # o_b satisfies `$other`, so both children are reachable. AND-ing the
        # lines would deny both.
        both = AuthContext.authenticated("acc_1", rbac_role([
          rbac_perm("read", "#{domain}.Order", ["$mine"]),
          rbac_perm("read", "#{domain}.Order", ["$other"]),
          rbac_perm("read", "#{domain}.Line"),
        ]))
        expect_rbac_authorized(db, domain, "Line", "l_a", both)
        expect_rbac_authorized(db, domain, "Line", "l_b", both)
        listed = Facet::Document::List.call(db, domain, "Line", auth_context: both).as(Facet::Document::List::Result)
        listed.items.map(&.id).sort!.should eq(["l_a", "l_b"])

        # A single scoped line still narrows: only the matching parent's child
        # is reachable.
        one = AuthContext.authenticated("acc_1", rbac_role([
          rbac_perm("read", "#{domain}.Order", ["$mine"]),
          rbac_perm("read", "#{domain}.Line"),
        ]))
        expect_rbac_authorized(db, domain, "Line", "l_a", one)
        expect_rbac_denied(db, domain, "Line", "l_b", one)
      end

      reset_parent_chain_scenario!

      # requires the parent chain to be readable for a child write
      with_db do |db|
        domain = chain_domain(db)
        ctx = AuthContext.authenticated("acc_1", rbac_role([
          rbac_perm("read", "#{domain}.Order", ["$mine"]),
          rbac_perm("update", "#{domain}.Line"),
        ]))
        WriteEnforcer.authorize_update(db, domain, "Line", "l_a", ctx).should be_true
        WriteEnforcer.authorize_update(db, domain, "Line", "l_b", ctx).should be_false
      end

      reset_parent_chain_scenario!

      # a bare-domain line covers every level of a document path
      with_db do |db|
        domain = chain_domain(db)
        # `read on <domain>` (path []) is the domain-wide scope: it grants
        # every doctype in the domain, so it covers the parent and the child
        # level alike. A regression here would strip document access from any
        # domain-wide role.
        ctx = AuthContext.authenticated("acc_1", rbac_role([rbac_perm("read", domain)]))
        ReadEnforcer.read_denied?(domain, "Order", ctx).should be_false
        ReadEnforcer.read_denied?(domain, "Line", ctx).should be_false
        expect_rbac_authorized(db, domain, "Line", "l_a", ctx)
        listed = Facet::Document::List.call(db, domain, "Line", auth_context: ctx).as(Facet::Document::List::Result)
        listed.items.map(&.id).sort!.should eq(["l_a", "l_b"])
      end
    end
  end
end
