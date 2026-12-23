# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "../../src/iam"
require "../../src/document"
require "../../src/rbac/auth_context"
require "../support/doctype_helper"
require "../support/agent_tools_helper"

# `Document::Backrefs` — the shared service behind the MCP `get_backrefs`
# tool and the HTTP `GET|QUERY /Api/:domain/:doctype/:id/backrefs` endpoint.
#
# Acceptance:
# - The fan-out covers every readable `(domain, doctype)` pair, across
#   domains, and carries the stub-row shape (`display_name` included).
# - The referrer side skips unreadable doctypes, AND-composes each readable
#   doctype's list scope, and excludes tombstoned rows.
# - A `?state=`-pinned reference is a distinct URN from the live one.
# - The target read gate is one non-disclosing `NotFound` (missing or denied).
# - `capped` reports honestly when the result set reaches the limit.
describe Facet::Document::Backrefs, tags: "db" do
  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
    end
  end

  it "finds referencing documents across doctypes in one call" do
    with_db do |db|
      domain, team_dt, project_dt, task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, task_dt, %({"name": "T1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      result = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id)
      result.should be_a(Facet::Document::Backrefs::Result)
      r = result.as(Facet::Document::Backrefs::Result)
      r.items.size.should eq(2)
      r.items.map(&.doc_type).sort!.should eq(["Project", "Task"])
      r.target_urn.should eq("urn:facet:#{domain}.#{team_dt}.#{team.id}")
      r.capped.should be_false

      # The label rides every stub row — null here, because the fixture
      # doctypes declare no display_name template.
      r.items.each(&.display_name.should(be_nil))
    end
  end

  it "carries the display_name of referrers whose doctype declares a template" do
    with_db do |db|
      domain, team_dt, _project_dt, _task_dt = build_backref_fixture(db)
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "Labelled", "domain": "#{domain}", "aggregate_root": true,
        "display_name": "{{ name }}",
        "fields": {
          "name": {"type": "string", "required": true},
          "team": {"type": "reference", "doctype": "#{domain}.#{team_dt}"}
        }
      }), Facet::RBAC::AuthContext.system)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, "Labelled", %({"name": "L1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      r = Facet::Document::Backrefs.call(db, ctx, domain, "Team", team.id).as(Facet::Document::Backrefs::Result)
      r.items.size.should eq(1)
      r.items.first.display_name.should eq("L1")
    end
  end

  it "includes a referrer from another domain" do
    with_db do |db|
      domain, team_dt, project_dt, _task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection

      # A second domain whose doctype references the cross-domain target.
      ensure_domain(db, "mcpbackx")
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "Note", "domain": "mcpbackx", "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {
          "name": {"type": "string", "required": true},
          "team": {"type": "reference", "doctype": "#{domain}.#{team_dt}"}
        }
      }), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, "mcpbackx", "Note", %({"name": "N1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)

      ctx = build_context(db, "iam.Roles.viewer")
      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      domains = r.items.map(&.domain).sort!.uniq!
      domains.should eq(["mcpback", "mcpbackx"])
    end
  end

  it "skips a doctype the role cannot read" do
    with_db do |db|
      domain, team_dt, project_dt, task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, task_dt, %({"name": "T1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)

      # Reader may read the Team target and Project, but not Task — the
      # Task referrer contributes nothing (silently skipped).
      role = Facet::RBAC::ActiveRole.new(
        role_id: "mcpback.reader",
        visible_tags: Set.new(["default"]),
        permissions: [
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: [team_dt]),
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: ["Project"]),
        ],
      )
      ctx = Facet::RBAC::AuthContext.authenticated(create_test_account(db), role)

      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, limit: 1).as(Facet::Document::Backrefs::Result)
      r.items.map(&.doc_type).should eq(["Project"])
      r.next_cursor.should be_nil
    end
  end

  it "narrows referrers by the role's scoped read permission" do
    with_db do |db|
      domain, team_dt, _project_dt, _task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection

      # A referrer doctype declaring a named scope over `name`, plus two
      # rows that split on it.
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "Scoped", "domain": "#{domain}", "aggregate_root": true,
        "display_name": "{{ name }}",
        "fields": {
          "name": {"type": "string", "required": true},
          "team": {"type": "reference", "doctype": "#{domain}.#{team_dt}"}
        },
        "scopes": {"pub": {"where": {"name": "Public"}, "description": "Public rows"}}
      }), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, "Scoped", %({"name": "Public", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, "Scoped", %({"name": "Private", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)

      # The role reads the target unrestricted and the referrer only
      # through its `pub` scope — the AND-composition hides "Private".
      ctx = build_context_with_permissions(db, [
        {"action" => "read", "on" => "#{domain}.#{team_dt}"},
        {"action" => "read", "on" => "#{domain}.Scoped", "scope" => "pub"},
      ])

      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      r.items.size.should eq(1)
      r.items.first.display_name.should eq("Public")
    end
  end

  # The fan-out visits only the doctypes `document_links` reports as
  # referring. A doctype that holds no link row for the target is never
  # queried — proven by deleting the link rows while the referrer
  # projections stay live: the referrers disappear, which a
  # `links @>` scan over `projections` would not do.
  it "queries only the doctypes that hold a link row for the target" do
    with_db do |db|
      domain, team_dt, project_dt, task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, task_dt, %({"name": "T1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      db.exec(
        "DELETE FROM document_links WHERE src_domain = $1 AND src_doctype = $2",
        domain, project_dt,
      )

      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      r.items.map(&.doc_type).should eq(["Task"])
    end
  end

  it "excludes a tombstoned referrer" do
    with_db do |db|
      domain, team_dt, project_dt, _task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "Keep", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      gone = Facet::Document::Create.call(db, domain, project_dt, %({"name": "Gone", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Delete.call(db, domain, project_dt, gone.id, Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      r.items.size.should eq(1)
      r.items.first.id.should_not eq(gone.id)
    end
  end

  it "does not match a state-pinned URN against the live document" do
    with_db do |db|
      domain, team_dt, project_dt, _task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}?state=01ARBDEMO0000000000000000"}), Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      # The pinned reference is a distinct URN — it does not match the
      # live target.
      r.items.size.should eq(0)
    end
  end

  it "answers NotFound for a missing target (non-disclosing)" do
    with_db do |db|
      domain, team_dt, _project_dt, _task_dt = build_backref_fixture(db)
      ctx = build_context(db, "iam.Roles.viewer")

      result = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, "absent")
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(404)
    end
  end

  it "answers 403 for a caller with no read grant on the target doctype" do
    with_db do |db|
      domain, team_dt, project_dt, _task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)

      # The role reads Project but holds no Team grant — a class-level
      # denial on the target doctype, answered 403 like the read side.
      # A grant holder that cannot see the target keeps the
      # non-disclosing 404, and no referrer row may leak either way.
      role = Facet::RBAC::ActiveRole.new(
        role_id: "mcpback.denied",
        visible_tags: Set.new(["default"]),
        permissions: [
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: ["Project"]),
        ],
      )
      ctx = Facet::RBAC::AuthContext.authenticated(create_test_account(db), role)

      result = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id)
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(403)
    end
  end

  it "reports capped honestly when the limit is reached" do
    with_db do |db|
      domain, team_dt, project_dt, task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, task_dt, %({"name": "T1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      r = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, limit: 1).as(Facet::Document::Backrefs::Result)
      r.items.size.should eq(1)
      r.capped.should be_true
    end
  end

  # `references_only` drops the two referrer kinds that are not genuine
  # cross-references: a sidecar (an attached record such as a comment) and an
  # owned child (`member_of` composition). Both still appear without the flag.
  it "drops sidecar and owned-child referrers when references_only is set" do
    with_db do |db|
      domain, team_dt, project_dt, _task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)

      # A sidecar (core domain, required read-only `target`) referencing the
      # target. The route owns `target`, so the create rides the system-write
      # shape the nested sidecar route uses.
      ensure_domain(db, "core")
      sidecar_dt = "Side#{unique_suffix(8)}"
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "#{sidecar_dt}", "domain": "core", "sidecar": true,
        "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {
          "target": {"type": "reference", "doctype": "#{domain}.#{team_dt}", "required": true, "read_only": true},
          "body": {"type": "string"}
        }
      }), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(
        db, "core", sidecar_dt,
        %({"target": "#{domain}.#{team_dt}.#{team.id}", "body": "attached"}),
        Facet::RBAC::AuthContext.system,
        allow_system_writes: true, skip_authorization: true,
      )

      # An owned child (`member_of`) referencing the target through a plain
      # reference field — a child doctype, so `references_only` drops it.
      parent_dt = "Box#{unique_suffix(8)}"
      child_dt = "Item#{unique_suffix(8)}"
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "#{parent_dt}", "domain": "#{domain}", "aggregate_root": true,
        "search": "{{ display_name }}",
        "fields": {"name": {"type": "string"}},
        "children": {"items": {"doctype": "#{child_dt}", "collection": true}}
      }), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{parent_dt}",
        "fields": {
          "name": {"type": "string"},
          "team": {"type": "reference", "doctype": "#{domain}.#{team_dt}"}
        }
      }), Facet::RBAC::AuthContext.system)
      Facet::Document::CreateWithChildren.call(
        db, domain, parent_dt,
        %({"$content": {"name": "Box"}, "$children": {"items": [{"name": "I1", "team": "#{team.id}"}]}}),
        Facet::RBAC::AuthContext.system,
      )

      ctx = build_context(db, "iam.Roles.viewer")

      all = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      all.items.map(&.doc_type).sort!.should eq([child_dt, project_dt, sidecar_dt].sort!)

      filtered = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, references_only: true).as(Facet::Document::Backrefs::Result)
      filtered.items.map(&.doc_type).should eq([project_dt])
    end
  end

  # B-99: a preview principal on a draft domain must not 500. The pair scan
  # applies the preview domain gate — a draft Project referrer comes back,
  # nothing from other domains, no exception.
  it "answers a preview principal with the bound draft's referrers only" do
    with_db do |db|
      draft = "_#{unique_suffix(12)}"
      Facet::Mutation::Client.create(
        db, "core", "Domain", doc_id: draft, content: %({"draft": true}),
        actioner_id: "system:test",
      )
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "Team", "domain": "#{draft}", "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {"name": {"type": "string", "required": true}}
      }), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, "core", "DocType", %({
        "doctype": "Project", "domain": "#{draft}", "aggregate_root": true, "search": "{{ display_name }}",
        "fields": {
          "name": {"type": "string", "required": true},
          "team": {"type": "reference", "doctype": "#{draft}.Team"}
        }
      }), Facet::RBAC::AuthContext.system)

      team = Facet::Document::Create.call(db, draft, "Team", %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      Facet::Document::Create.call(db, draft, "Project", %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)

      ctx = Facet::RBAC::AuthContext.preview("account_1", draft)
      r = Facet::Document::Backrefs.call(db, ctx, draft, "Team", team.id).as(Facet::Document::Backrefs::Result)
      r.items.map(&.doc_type).should eq(["Project"])
      r.items.map(&.domain).uniq!.should eq([draft])
    end
  end

  describe "bounded referring-pair enumeration" do
    after_each do
      Facet::Document::Backrefs.pair_batch_size = Facet::Document::Backrefs::PAIR_PAGE_SIZE
    end

    it "preserves items, target URN, limit, and capped across batch boundaries" do
      with_db do |db|
        domain, team_dt, project_dt, task_dt = build_backref_fixture(db)
        team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
        project = Facet::Document::Create.call(db, domain, project_dt, %({"name": "P1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
        task = Facet::Document::Create.call(db, domain, task_dt, %({"name": "T1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
        ctx = build_context(db, "iam.Roles.viewer")
        Facet::Document::Backrefs.pair_batch_size = 1

        all = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, limit: 100).as(Facet::Document::Backrefs::Result)
        all.items.map(&.id).sort!.should eq([project.id, task.id].sort!)
        all.target_urn.should eq("urn:facet:#{domain}.#{team_dt}.#{team.id}")
        all.capped.should be_false

        limited = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, limit: 1).as(Facet::Document::Backrefs::Result)
        limited.items.size.should eq(1)
        limited.items.first.id.should eq(all.items.first.id)
        limited.target_urn.should eq(all.target_urn)
        limited.capped.should be_true
        limited.next_cursor.should_not be_nil
      end
    end
  end

  it "walks keyset pages within and across doctypes without duplicates" do
    with_db do |db|
      domain, team_dt, project_dt, task_dt = build_backref_fixture(db)
      team = Facet::Document::Create.call(db, domain, team_dt, %({"name": "Core"}), Facet::RBAC::AuthContext.system).as(Facet::Document::Create::Result).projection
      2.times do |i|
        Facet::Document::Create.call(db, domain, project_dt, %({"name": "P#{i}", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      end
      Facet::Document::Create.call(db, domain, task_dt, %({"name": "T1", "team": "#{team.id}"}), Facet::RBAC::AuthContext.system)
      ctx = build_context(db, "iam.Roles.viewer")

      all = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id).as(Facet::Document::Backrefs::Result)
      all.items.map(&.doc_type).should eq([project_dt, project_dt, task_dt])
      all.items.first(2).map(&.id).should eq(all.items.first(2).map(&.id).sort!)
      expected = all.items.map(&.id)

      actual = [] of String
      cursor : String? = nil
      loop do
        page = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, limit: 1, cursor: cursor).as(Facet::Document::Backrefs::Result)
        actual.concat(page.items.map(&.id))
        cursor = page.next_cursor
        break if cursor.nil?
      end
      actual.should eq(expected)
      actual.uniq!.size.should eq(expected.size)

      exact = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, limit: 3).as(Facet::Document::Backrefs::Result)
      exact.items.size.should eq(3)
      exact.next_cursor.should be_nil

      invalid = Facet::Document::Backrefs.call(db, ctx, domain, team_dt, team.id, cursor: "bad")
      invalid.as(Facet::ServiceError).status.should eq(422)
    end
  end
end
