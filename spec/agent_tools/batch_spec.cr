# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/iam"
require "../../src/document"
require "../../src/rbac/auth_context"
require "../../src/agent_tools"
require "../support/doctype_helper"
require "../support/agent_tools_helper"

# The `batch` tool through direct `AgentTools.call`, without JSON-RPC framing.
# An ordered list of writes runs in one transaction.
#
# Acceptance:
# - Three creates land together.
# - A failing op (3 of 5) rolls the whole batch back — nothing lands.
# - Every mutation of a batch shares one `cause_trace`.
# - The op cap raises (`Capped`).
# - A malformed op fails before any transaction opens.
describe "AgentTools::Batch", tags: "db" do
  before_each do
    with_db do |db|
      seed_iam_doctypes(db)
    end
  end

  it "applies three creates atomically" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch", with_promote: false)
      ctx = build_context(db, "iam.Roles.editor")

      result = call_tool(ctx, "batch", %({
        "ops": [
          {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "A"}},
          {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "B"}},
          {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "C"}}
        ]
      }))
      items = result.as_h["data"].as_a
      items.size.should eq(3)
      names = items.map(&.as_h["data"].as_h["name"].as_s).sort!
      names.should eq(["A", "B", "C"])

      # The documents are visible after the commit.
      listed = call_tool(ctx, "list_documents", %({"domain": "#{domain}", "doctype": "#{doctype}"}))
      listed.as_h["meta"].as_h["total"].as_i64.should eq(3)
    end
  end

  it "rolls the whole batch back when a later op fails" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch", with_promote: false)
      ctx = build_context(db, "iam.Roles.editor")

      ex = expect_raises(Facet::AgentTools::InvalidParams, /op 2/) do
        call_tool(ctx, "batch", %({
          "ops": [
            {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "A"}},
            {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "B"}},
            {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {}}
          ]
        }))
      end
      # The structured validation details of the failing op ride along.
      ex.data.not_nil!.as_h["reason"].as_s.should eq("batch_op_failed")
      ex.data.not_nil!.as_h["op_index"].as_i64.should eq(2)

      # Nothing landed — not even op 0 and op 1.
      listed = call_tool(ctx, "list_documents", %({"domain": "#{domain}", "doctype": "#{doctype}"}))
      listed.as_h["meta"].as_h["total"].as_i64.should eq(0)
    end
  end

  it "shares one cause_trace across every mutation of the batch" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch")
      ctx = build_context(db, "iam.Roles.admin")

      created = call_tool(ctx, "create_document", %({"domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "Seed"}}))
      doc_id = created.as_h["meta"].as_h["id"].as_s

      # A second document so the batch can update one and action the other
      # (two updates on one doc inside the coalesce window would fold into
      # one mutation row — the documented coalescing contract).
      created2 = call_tool(ctx, "create_document", %({"domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "Seed2"}}))
      doc_id2 = created2.as_h["meta"].as_h["id"].as_s

      result = call_tool(ctx, "batch", %({
        "ops": [
          {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_id}", "patch": {"name": "One"}},
          {"op": "action", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_id}", "action": "promote", "args": {"new_title": "Two"}},
          {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_id2}", "patch": {"name": "Three"}}
        ]
      }))
      trace = result.as_h["meta"].as_h["trace"].as_s
      trace.should_not be_empty

      mutations = call_tool(ctx, "list_mutations", %({
        "domain": "#{domain}", "doctype": "#{doctype}",
        "filters": {"trace": "#{trace}"}
      }))
      items = mutations.as_h["data"].as_a
      # The two direct writes (updates) share the batch trace. The action
      # op keeps the action's own cause — the same rule as the standalone
      # call_action (the action name is the more precise provenance).
      items.size.should eq(2)
      items.all?(&.as_h["cause_trace"].as_s.==(trace)).should be_true
    end
  end

  it "raises Capped over the op cap" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch", with_promote: false)
      ctx = build_context(db, "iam.Roles.editor")
      cap = Facet::Config.instance.mcp.max_batch_ops
      ops = (cap + 1).times.map { |i| %({"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "D#{i}"}}) }.join(",")

      ex = expect_raises(Facet::AgentTools::Capped) do
        call_tool(ctx, "batch", %({"ops": [#{ops}]}))
      end
      ex.data.not_nil!.as_h["reason"].as_s.should eq("capped")
    end
  end

  it "rejects a malformed op before any write lands" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch", with_promote: false)
      ctx = build_context(db, "iam.Roles.editor")

      ex = expect_raises(Facet::AgentTools::InvalidParams, /unknown kind/) do
        call_tool(ctx, "batch", %({
          "ops": [
            {"op": "upsert", "domain": "#{domain}", "doctype": "#{doctype}"}
          ]
        }))
      end
      ex.data.not_nil!.as_h["op_index"].as_i64.should eq(0)

      # No document was created.
      listed = call_tool(ctx, "list_documents", %({"domain": "#{domain}", "doctype": "#{doctype}"}))
      listed.as_h["meta"].as_h["total"].as_i64.should eq(0)
    end
  end

  it "applies a mixed create-and-update sequence in order" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch", with_promote: false)
      ctx = build_context(db, "iam.Roles.editor")
      seed = create_doc_via_service(db, domain, doctype, %({"name": "Seed"}))

      result = call_tool(ctx, "batch", %({
        "ops": [
          {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{seed}", "patch": {"name": "Renamed"}},
          {"op": "create", "domain": "#{domain}", "doctype": "#{doctype}", "content": {"name": "New"}},
          {"op": "delete", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{seed}"}
        ]
      }))
      items = result.as_h["data"].as_a
      items.size.should eq(3)
      items[0].as_h["op"].as_s.should eq("update")
      items[1].as_h["op"].as_s.should eq("create")
      items[2].as_h["op"].as_s.should eq("delete")

      # The created document survives; the updated one is tombstoned.
      listed = call_tool(ctx, "list_documents", %({"domain": "#{domain}", "doctype": "#{doctype}"}))
      listed.as_h["meta"].as_h["total"].as_i64.should eq(1)
      listed.as_h["data"].as_a.first.as_h["data"].as_h["name"].as_s.should eq("New")
    end
  end

  # Two batches touch the same two targets in opposite op order. Both take
  # the combined lock set root-first before the first op, so they serialize
  # instead of deadlocking on each other's first target.
  it "serializes opposite-order batches on the same documents" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatchlock", with_promote: false)
      ctx = build_context(db, "iam.Roles.editor")
      first = create_doc_via_service(db, domain, doctype, %({"name": "One"}))
      second = create_doc_via_service(db, domain, doctype, %({"name": "Two"}))
      doc_low, doc_high = [first, second].sort

      blocker_pool = db_open
      blocker = blocker_pool.checkout
      b_done = Channel(String).new(1)
      a_done = Channel(String).new(1)
      b_app = "batch-b-#{unique_suffix(6)}"
      a_app = "batch-a-#{unique_suffix(6)}"
      begin
        blocker.exec("BEGIN")
        blocker.query_one(
          "SELECT 1 FROM projections WHERE id = $1 FOR UPDATE",
          doc_high, as: Int32).should eq(1)

        spawn do
          outcome = begin
            Facet::Database.with_db(:read_write) do |conn|
              conn.exec("SELECT set_config('application_name', $1, false)", b_app)
              call_tool(ctx, "batch", %({
                "ops": [
                  {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_high}", "patch": {"name": "B-high"}},
                  {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_low}", "patch": {"name": "B-low"}}
                ]
              }))
            end
            "ok"
          rescue ex
            "error #{ex.class}: #{ex.message}"
          end
          b_done.send(outcome)
        end
        batch_lock_wait(db, b_app, b_done, "the first batch lock wait")

        spawn do
          outcome = begin
            Facet::Database.with_db(:read_write) do |conn|
              conn.exec("SELECT set_config('application_name', $1, false)", a_app)
              call_tool(ctx, "batch", %({
                "ops": [
                  {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_low}", "patch": {"name": "A-low"}},
                  {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_high}", "patch": {"name": "A-high"}}
                ]
              }))
            end
            "ok"
          rescue ex
            "error #{ex.class}: #{ex.message}"
          end
          a_done.send(outcome)
        end
        batch_lock_wait(db, a_app, a_done, "the second batch lock wait")

        blocker.exec("COMMIT")
        batch_lock_receive(b_done, "the first batch result").should eq("ok")
        batch_lock_receive(a_done, "the second batch result").should eq("ok")

        names = db.query_all(
          "SELECT content->>'name' FROM projections WHERE id IN ($1, $2)",
          doc_low, doc_high, as: String).sort
        names.should eq(["A-high", "A-low"])
      ensure
        (blocker.exec("ROLLBACK") rescue nil)
        blocker.close
        blocker_pool.close
      end
    end
  end

  it "rejects a core.DocType create whose parent_id disagrees with content.domain" do
    with_db do |db|
      Facet::Doctype::Seed.ensure_doctype_definition(db, "core", "DocType")
      ensure_domain(db, "mcpdoctype")
      ensure_domain(db, "mcpother")
      ctx = build_context_with_permissions(db, [
        {"action" => "create", "on" => "*.*"},
        {"action" => "read", "on" => "*.*"},
      ])
      doctype = "Mismatch#{unique_suffix}"
      doc_id = "mcpdoctype.#{doctype}"
      content = %({"doctype": "#{doctype}", "domain": "mcpdoctype", "schema_version": 1, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}})

      ex = expect_raises(Facet::AgentTools::NotFound) do
        call_tool(ctx, "create_document", %({"domain": "core", "doctype": "DocType", "parent_id": "mcpother", "content": #{content}}))
      end
      ex.data.not_nil!.as_h["reason"].as_s.should eq("not_found")
      db.query_one("SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1", doc_id, as: Int64).should eq(0)

      batch_ex = expect_raises(Facet::AgentTools::InvalidParams, /op 0/) do
        call_tool(ctx, "batch", %({"ops": [{"op": "create", "domain": "core", "doctype": "DocType", "parent_id": "mcpother", "content": #{content}}]}))
      end
      batch_ex.data.not_nil!.as_h["op_index"].as_i64.should eq(0)
      db.query_one("SELECT COUNT(*) FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1", doc_id, as: Int64).should eq(0)
    end
  end

  it "rejects a mismatched core.DocType create before locking the unrelated Domain" do
    with_db do |db|
      Facet::Doctype::Seed.ensure_doctype_definition(db, "core", "DocType")
      ensure_domain(db, "mcpdoctype")
      ensure_domain(db, "mcpother")
      ctx = build_context_with_permissions(db, [
        {"action" => "create", "on" => "*.*"},
        {"action" => "read", "on" => "*.*"},
      ])
      doctype = "Mismatch#{unique_suffix}"
      content = %({"doctype": "#{doctype}", "domain": "mcpdoctype", "schema_version": 1, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}})

      blocker_pool = db_open
      blocker = blocker_pool.checkout
      done = Channel(String).new(1)
      begin
        blocker.exec("BEGIN")
        blocker.query_one(
          "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = 'mcpother' FOR UPDATE",
          as: Int32).should eq(1)

        spawn do
          outcome = begin
            Facet::Database.with_db(:read_write) do |_conn|
              call_tool(ctx, "batch", %({"ops": [{"op": "create", "domain": "core", "doctype": "DocType", "parent_id": "mcpother", "content": #{content}}]}))
            end
            "ok"
          rescue ex : Facet::AgentTools::InvalidParams
            "invalid #{ex.data.try(&.as_h["op_index"]?.try(&.as_i64?))}"
          rescue ex
            "error #{ex.class}: #{ex.message}"
          end
          done.send(outcome)
        end

        received = select
        when value = done.receive
          value
        when timeout 2.seconds
          "timeout"
        end
        received.should eq("invalid 0")
      ensure
        (blocker.exec("ROLLBACK") rescue nil)
        blocker.close
        blocker_pool.close
      end
    end
  end

  it "runs class gates before taking the combined lock set" do
    with_db do |db|
      domain, doctype = build_simple_doctype(db, "mcpbatch", with_promote: false)
      doc_id = create_doc_via_service(db, domain, doctype, %({"name": "Locked"}))
      ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
        rbac_perm("read", "#{domain}.#{doctype}"),
      ], "batch_gate_role"))

      blocker_pool = db_open
      blocker = blocker_pool.checkout
      done = Channel(String).new(1)
      begin
        blocker.exec("BEGIN")
        blocker.query_one("SELECT 1 FROM projections WHERE id = $1 FOR UPDATE", doc_id, as: Int32).should eq(1)

        spawn do
          outcome = begin
            Facet::Database.with_db(:read_write) do |_conn|
              call_tool(ctx, "batch", %({
                "ops": [
                  {"op": "update", "domain": "#{domain}", "doctype": "#{doctype}", "doc_id": "#{doc_id}", "patch": {"name": "Denied"}}
                ]
              }))
            end
            "ok"
          rescue ex : Facet::AgentTools::InvalidParams
            index = ex.data.try(&.as_h["op_index"]?.try(&.as_i64?))
            "invalid #{index}"
          rescue ex
            "error #{ex.class}: #{ex.message}"
          end
          done.send(outcome)
        end

        received = select
        when outcome = done.receive
          outcome
        when timeout 3.seconds
          "timeout"
        end
        received.should eq("invalid 0")
      ensure
        (blocker.exec("ROLLBACK") rescue nil)
        blocker.close
        blocker_pool.close
      end
    end
  end

  describe "child chains" do
    it "creates a child when every level is allowed" do
      with_db do |db|
        domain = "mcpbatch"
        root, child, _grand = batch_child_chain_fixture(db, domain)
        root_id = create_doc_via_service(db, domain, root, %({"name": "Root", "owner_id": "alice"}))
        ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
        ], "batch_child_role"))

        result = call_tool(ctx, "batch", %({
          "ops": [
            {"op": "create", "domain": "#{domain}", "doctype": "#{child}",
             "content": {"label": "C"}, "parent_id": "#{root_id}"}
          ]
        }))
        items = result.as_h["data"].as_a
        items.size.should eq(1)
        items[0].as_h["meta"].as_h["parent_id"].as_s.should eq(root_id)
      end
    end

    it "rolls back when a child op misses ancestor read access" do
      with_db do |db|
        domain = "mcpbatch"
        root, child, grand = batch_child_chain_fixture(db, domain)
        root_id = create_doc_via_service(db, domain, root, %({"name": "Root", "owner_id": "alice"}))
        child_id = create_child_doc_via_service(db, domain, child, root_id, %({"label": "Child", "owner_id": "alice"}))
        ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
          rbac_perm("read", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ], "batch_child_role"))
        before = batch_child_count(db, domain, root)

        ex = expect_raises(Facet::AgentTools::InvalidParams, /op 1/) do
          call_tool(ctx, "batch", %({
            "ops": [
              {"op": "create", "domain": "#{domain}", "doctype": "#{root}", "content": {"name": "Extra", "owner_id": "alice"}},
              {"op": "create", "domain": "#{domain}", "doctype": "#{grand}",
               "content": {"body": "N"}, "parent_id": "#{child_id}"}
            ]
          }))
        end
        ex.data.not_nil!.as_h["op_index"].as_i64.should eq(1)
        batch_child_count(db, domain, root).should eq(before)
        batch_child_count(db, domain, grand).should eq(0)
      end
    end

    it "rolls back when a child op has a wrong parent link" do
      with_db do |db|
        domain = "mcpbatch"
        root, child, grand = batch_child_chain_fixture(db, domain)
        root_id = create_doc_via_service(db, domain, root, %({"name": "Root", "owner_id": "alice"}))
        ctx = Facet::RBAC::AuthContext.authenticated("alice", rbac_role([
          rbac_perm("read", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{root}"),
          rbac_perm("create", "#{domain}.#{child}"),
          rbac_perm("create", "#{domain}.#{grand}"),
        ], "batch_child_role"))
        before = batch_child_count(db, domain, root)

        ex = expect_raises(Facet::AgentTools::InvalidParams, /op 1/) do
          call_tool(ctx, "batch", %({
            "ops": [
              {"op": "create", "domain": "#{domain}", "doctype": "#{root}", "content": {"name": "Extra", "owner_id": "alice"}},
              {"op": "create", "domain": "#{domain}", "doctype": "#{grand}",
               "content": {"body": "N"}, "parent_id": "#{root_id}"}
            ]
          }))
        end
        ex.data.not_nil!.as_h["op_index"].as_i64.should eq(1)
        batch_child_count(db, domain, root).should eq(before)
        batch_child_count(db, domain, grand).should eq(0)
      end
    end
  end
end

private def batch_lock_waiting?(db : DB::Connection, app_name : String) : Bool
  db.query_one(
    "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() " \
    "AND application_name = $1 AND wait_event_type = 'Lock'",
    app_name, as: Int64) > 0
end

private def batch_lock_wait(
  db : DB::Connection,
  app_name : String,
  done : Channel(String),
  description : String,
) : Nil
  deadline = Time.utc + 10.seconds
  loop do
    return if batch_lock_waiting?(db, app_name)
    select
    when outcome = done.receive
      raise "#{description}: worker finished before its lock wait: #{outcome}"
    when timeout 10.milliseconds
    end
    raise "Timed out waiting for #{description}" if Time.utc >= deadline
  end
end

private def batch_lock_receive(done : Channel(String), description : String) : String
  select
  when outcome = done.receive
    outcome
  when timeout 20.seconds
    raise "Timed out waiting for #{description}"
  end
end

private def batch_child_chain_fixture(db, domain : String)
  ensure_domain(db, domain)
  suffix = unique_suffix
  root = "R#{suffix}"
  child = "C#{suffix}"
  grand = "G#{suffix}"
  definitions = {
    root  => %({"doctype": "#{root}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}, "owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}, "children": {"items": {"doctype": "#{child}", "collection": true}}}),
    child => %({"doctype": "#{child}", "domain": "#{domain}", "aggregate_root": false, "member_of": "#{root}", "fields": {"label": {"type": "string"}, "owner_id": {"type": "string"}}, "scopes": {"mine": {"where": {"owner_id": "$self"}}}, "children": {"notes": {"doctype": "#{grand}", "collection": true}}}),
    grand => %({"doctype": "#{grand}", "domain": "#{domain}", "aggregate_root": false, "member_of": "#{child}", "fields": {"body": {"type": "string"}}}),
  }
  definitions.each do |doctype, defn|
    Facet::Doctype::DefinitionStore.invalidate("#{domain}.#{doctype}")
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", defn, Facet::RBAC::AuthContext.system))
  end
  {root, child, grand}
end

private def batch_child_count(db, domain : String, doctype : String) : Int64
  db.query_one(
    "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL",
    domain, doctype, as: Int64)
end
