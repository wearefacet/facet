# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"

# Seeds the corpus (roles + role templates) and clears the definition cache
# so the freshly-seeded doctypes resolve.
private def seed_role_composition(db)
  restore_seeded_baseline(db)
  Facet::Doctype::DefinitionStore.cache.clear
end

private def create_role_template(db, name, permissions, tags = %({"*.*": ["default"]}))
  body = %({"name": "#{name}", "label": "#{name}", "description": "concern #{name}", "permissions": #{permissions}, "visible_tags": #{tags}})
  Facet::Document::Create.call(db, "iam", "RoleTemplate", body, Facet::RBAC::AuthContext.system)
end

private def create_composed_role(db, name, extra = "")
  body = %({"name": "#{name}", "level": 20, "description": "role #{name}"#{extra}})
  Facet::Document::Create.call(db, "iam", "Roles", body, Facet::RBAC::AuthContext.system)
end

private def created_role_content(result)
  result.as(Facet::Document::Create::Result).projection.content
end

# True once some transaction waits for an advisory lock — the spawned
# delete has reached the shared template lock. The probe counts
# *ungranted* locks: the racer's own held lock is granted from the moment
# it takes it and must not satisfy the wait. Scoped to the worker database:
# `pg_locks` is cluster-wide, so an unrelated waiter on another database
# must not satisfy the check.
private def waiting_on_advisory_lock?(db : DB::Connection) : Bool
  n = db.query_one(
    "SELECT count(*) FROM pg_locks " \
    "WHERE NOT granted AND locktype = 'advisory' " \
    "AND database = (SELECT oid FROM pg_database WHERE datname = current_database())",
    as: Int64,
  )
  n > 0
end

# Blocks until the spawned delete shows up as an ungranted advisory-lock
# waiter. A waiter that never appears fails the example instead of
# spinning to a silent timeout.
private def await_advisory_waiter(db : DB::Connection, context : String) : Nil
  deadline = Time.utc + 10.seconds
  until waiting_on_advisory_lock?(db)
    fail "#{context}: the raced delete never reached the template lock" if Time.utc >= deadline
    sleep 10.milliseconds
  end
end

module Facet::RBAC
  describe RoleComposition, tags: "db" do
    it "composes a role from its templates" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)

        result = create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"]))
        result.should be_a(Facet::Document::Create::Result)
        content = created_role_content(result)
        content["template_refs"].as_a.map(&.as_s).should eq(["sales_rep"])
        content["permissions"].as_a.size.should eq(1)
        content["permissions"].as_a[0]["action"].as_s.should eq("read")
        content["visible_tags"].as_h["*.*"].as_a.map(&.as_s).should eq(["default"])
      end
    end

    it "collapses duplicate template refs on write" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)

        result = create_composed_role(db, "sales", %(, "template_refs": ["sales_rep", "sales_rep"]))
        result.should be_a(Facet::Document::Create::Result)
        content = created_role_content(result)
        content["template_refs"].as_a.map(&.as_s).should eq(["sales_rep"])
        content["permissions"].as_a.size.should eq(1)
      end
    end

    it "rejects a write that names templates and carries rights" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)

        result = create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"], "permissions": [{"action": "read", "on": "core.Domain"}]))
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(422)
        result.as(Facet::ServiceError).details.try(&.any?(&.code.==("ambiguous_composition"))).should be_true
      end
    end

    it "rejects an unknown template ref" do
      with_db do |db|
        seed_role_composition(db)
        result = create_composed_role(db, "sales", %(, "template_refs": ["nope"]))
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(422)
        result.as(Facet::ServiceError).details.try(&.any?(&.code.==("unknown_template"))).should be_true
      end
    end

    it "turns a composed role custom when its rights are written" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)

        result = Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"permissions": [{"action": "read", "on": "core.Domain"}, {"action": "update", "on": "core.Domain"}]}),
          Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)
        content = result.as(Facet::Document::Update::Result).projection.content
        content["template_refs"].as_a.should be_empty
        content["permissions"].as_a.size.should eq(2)
        content["derived_from"].as_h["refs"].as_a.map(&.as_s).should eq(["sales_rep"])
        content["derived_from"].as_h["detached_by"].as_s.should eq("system")
      end
    end

    it "detaches a composed role on an explicit empty template_refs" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)

        result = Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"template_refs": []}), Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)
        content = result.as(Facet::Document::Update::Result).projection.content
        content["template_refs"].as_a.should be_empty
        # The current materialized rights are kept.
        content["permissions"].as_a.size.should eq(1)
        content["derived_from"].as_h["refs"].as_a.map(&.as_s).should eq(["sales_rep"])
      end
    end

    it "re-merges a multi-ref role from the refs a write keeps" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_role_template(db, "sales_manager", %([{"action": "update", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep", "sales_manager"])).should be_a(Facet::Document::Create::Result)

        # The template-delete remove resolution: the role keeps the refs
        # that remain, and the compose path re-merges its rights from them.
        result = Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"template_refs": ["sales_manager"]}),
          Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)
        content = result.as(Facet::Document::Update::Result).projection.content
        content["template_refs"].as_a.map(&.as_s).should eq(["sales_manager"])
        content["permissions"].as_a.size.should eq(1)
        content["permissions"].as_a[0]["action"].as_s.should eq("update")
        content.as_h.has_key?("derived_from").should be_false

        # The ref is gone, so the template delete the resolution ends with
        # passes its in-use guard.
        Facet::Document::Delete.call(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep",
          Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Delete::Result)
      end
    end

    it "lands the empty-merge rights write as a custom role with no rights" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)

        # The remove resolution when the deleted template was the only ref:
        # the empty merge goes out as an explicit rights write — the role
        # becomes custom with no rights, and the provenance stays.
        result = Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"permissions": [], "visible_tags": {"*.*": ["default"]}}),
          Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)
        content = result.as(Facet::Document::Update::Result).projection.content
        content["template_refs"].as_a.should be_empty
        content["permissions"].as_a.should be_empty
        content["derived_from"].as_h["refs"].as_a.map(&.as_s).should eq(["sales_rep"])

        Facet::Document::Delete.call(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep",
          Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Delete::Result)
      end
    end

    it "keeps the stored provenance when a PATCH mentions derived_from" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)
        Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"template_refs": []}), Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Update::Result)
        stored = Facet::Mutation::Client.fetch_content(db, "iam", "Roles", "iam.Roles.sales")["derived_from"]

        # An explicit null (the minimal mention) keeps the stored object.
        result = Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"derived_from": null}), Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)
        content = result.as(Facet::Document::Update::Result).projection.content
        content["derived_from"].should eq(stored)

        # A whole-document echo (a read-modify-write client) keeps it too.
        result = Facet::Document::Update.call(db, "iam", "Roles", "iam.Roles.sales",
          %({"description": "echo", "derived_from": #{stored.to_json}}), Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)
        content = result.as(Facet::Document::Update::Result).projection.content
        content["derived_from"].should eq(stored)
        content["description"].as_s.should eq("echo")
      end
    end

    it "drops a client supplied derived_from on create" do
      with_db do |db|
        seed_role_composition(db)
        result = create_composed_role(db, "sales", %(, "derived_from": {"refs": ["sales_rep"]}))
        result.should be_a(Facet::Document::Create::Result)
        created_role_content(result).as_h.has_key?("derived_from").should be_false
      end
    end

    it "propagates a template update to every composed role" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)

        # Widen the template: add an update line.
        result = Facet::Document::Update.call(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep",
          %({"permissions": [{"action": "read", "on": "core.Domain"}, {"action": "update", "on": "core.Domain"}]}),
          Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::Document::Update::Result)

        role = Facet::Mutation::Client.fetch_content(db, "iam", "Roles", "iam.Roles.sales")
        role["permissions"].as_a.size.should eq(2)
      end
    end

    it "refuses to delete a referenced template" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)

        result = Facet::Document::Delete.call(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep", Facet::RBAC::AuthContext.system)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(409)
      end
    end

    it "locks and verifies referenced templates, failing closed for a missing one" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)

        Facet::Database.with_transaction(db) do |txn|
          RoleComposition.lock_and_verify_templates(txn, ["sales_rep"]).should be_nil
          err = RoleComposition.lock_and_verify_templates(txn, ["gone"])
          err.should be_a(Facet::ServiceError)
          err.as(Facet::ServiceError).status.should eq(422)
        end
      end
    end

    it "serializes a template delete with a reference added while it waits on the lock" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)

        # A *buffered* channel: the delete fiber ships exactly one outcome
        # and never blocks on the send, so it always finishes and returns
        # its pooled connection — even when the example stops receiving (a
        # failed wait, a timeout). An unbuffered channel would strand the
        # fiber, and its connection, forever on the send.
        done = Channel(Facet::Document::Delete::Result | Facet::ServiceError | Exception).new(1)

        racer_pool = DB.open(ENV.fetch("DATABASE_URL"))
        begin
          racer = racer_pool.checkout
          begin
            racer.exec("SET statement_timeout = 0")
            racer.exec("BEGIN")
            # Hold the shared template lock so the delete's authoritative
            # check waits behind it.
            RoleComposition.lock_template(racer, "sales_rep")

            spawn(name: "raced-template-delete") do
              outcome : Facet::Document::Delete::Result | Facet::ServiceError | Exception? = nil
              begin
                Facet::Database.with_db do |victim|
                  victim.exec("SET statement_timeout = 0")
                  begin
                    outcome = Facet::Document::Delete.call(victim, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep", Facet::RBAC::AuthContext.system)
                  ensure
                    victim.exec("SET statement_timeout = #{Facet::Database.statement_timeout_ms || 0}")
                  end
                end
              rescue ex
                outcome = ex
              end
              done.send(outcome.not_nil!)
            end

            await_advisory_waiter(racer, "delete")

            # A role that references the template lands while the delete
            # waits. The preflight check already passed (no role existed);
            # the authoritative check under the lock must see this row.
            racer.exec(
              "INSERT INTO projections (domain, doc_type, id, content, state, updated_at, created_at) " \
              "VALUES ('iam', 'Roles', 'iam.Roles.racer', $1::jsonb, 'racer-state', now(), now())",
              %({"template_refs": ["sales_rep"]}),
            )
            racer.exec("COMMIT")

            outcome : Facet::Document::Delete::Result | Facet::ServiceError | Exception? = nil
            timed_out = false
            select
            when outcome = done.receive
            when timeout 20.seconds
              timed_out = true
            end
            timed_out.should be_false
            outcome.should be_a(Facet::ServiceError)
            outcome.as(Facet::ServiceError).status.should eq(409)
          ensure
            begin
              racer.exec("ROLLBACK")
            rescue
              nil
            end
            racer.release
          end
        ensure
          racer_pool.close
        end
      end
    end

    it "reports the impact of a proposed template content" do
      with_db do |db|
        seed_role_composition(db)
        create_role_template(db, "sales_rep", %([{"action": "read", "on": "core.Domain"}])).should be_a(Facet::Document::Create::Result)
        create_composed_role(db, "sales", %(, "template_refs": ["sales_rep"])).should be_a(Facet::Document::Create::Result)

        proposed = JSON.parse(%({"permissions": [{"action": "read", "on": "core.Domain"}, {"action": "update", "on": "core.Domain"}]}))
        impact = RoleTemplateImpact.call(db, "sales_rep", proposed)
        roles = impact["roles"].as_a
        roles.size.should eq(1)
        roles[0]["role"].as_s.should eq("iam.Roles.sales")
        roles[0]["lines_added"].as_a.size.should eq(1)
        roles[0]["widens"].as_bool.should be_true
      end
    end
  end
end
