# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "pg"
require "../../src/audit"
require "../../src/document"
require "../../src/rbac"

private alias ClusterLockOutcome = Facet::Audit::Rollback::Result | Facet::Audit::Rollback::ClusterResult | Facet::ServiceError | Exception

private def cluster_lock_define_branch(db, domain, root, children) : Nil
  child_definitions = children.map_with_index do |child, index|
    %("child#{index}": {"doctype": "#{child}", "collection": true})
  end.join(",")
  root_body = %({"doctype": "#{root}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ name }}", "fields": {"name": {"type": "string"}}, "children": {#{child_definitions}}})
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", root_body, Facet::RBAC::AuthContext.system))

  children.each do |child|
    child_body = %({"doctype": "#{child}", "domain": "#{domain}", "member_of": "#{root}", "fields": {"label": {"type": "string"}}})
    expect_create_success(Facet::Document::Create.call(db, "core", "DocType", child_body, Facet::RBAC::AuthContext.system))
  end
end

private def cluster_lock_create_child(db, domain, doc_type, parent_id, trace) : NamedTuple(id: String, mutation_id: String)
  created = expect_create_success(Facet::Document::Create.call(
    db, domain, doc_type, %({"label": "original"}), Facet::RBAC::AuthContext.system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  ))
  mutation_id = Facet::Mutation::Client.update(
    db, domain, doc_type, created.projection.id,
    %({"set": [{"path": ["label"], "value": "changed"}], "unset": []}),
    actioner_id: "spec",
    cause: Facet::Mutation::Cause.new(kind: Facet::Mutation::CauseKind::Request, trace: trace),
  )
  {id: created.projection.id, mutation_id: mutation_id}
end

private def cluster_lock_fixture(db, domain)
  suffix = unique_suffix(6)
  root_a = "Rt#{suffix}A"
  root_b = "Rt#{suffix}B"
  child_a = "Ch#{suffix}A"
  child_b = "Ch#{suffix}B"
  child_c = "Ch#{suffix}C"
  child_d = "Ch#{suffix}D"
  cluster_lock_define_branch(db, domain, root_a, [child_a, child_d])
  cluster_lock_define_branch(db, domain, root_b, [child_b, child_c])

  root_a_id = expect_create_success(Facet::Document::Create.call(
    db, domain, root_a, %({"name": "A"}), Facet::RBAC::AuthContext.system,
  )).projection.id
  root_b_id = expect_create_success(Facet::Document::Create.call(
    db, domain, root_b, %({"name": "B"}), Facet::RBAC::AuthContext.system,
  )).projection.id

  trace_a = Facet::Util::ScriptHelpers.ulid
  trace_b = Facet::Util::ScriptHelpers.ulid
  a = cluster_lock_create_child(db, domain, child_a, root_a_id, trace_a)
  b = cluster_lock_create_child(db, domain, child_b, root_b_id, trace_a)
  c = cluster_lock_create_child(db, domain, child_c, root_b_id, trace_b)
  d = cluster_lock_create_child(db, domain, child_d, root_a_id, trace_b)

  {
    root_a:    {doc_type: root_a, id: root_a_id},
    child_a:   {doc_type: child_a, id: a[:id]},
    child_ids: [a[:id], b[:id], c[:id], d[:id]],
    target_a:  a[:mutation_id],
    target_c:  c[:mutation_id],
  }
end

private def cluster_lock_spawn(name : String, done : Channel(ClusterLockOutcome), domain : String, mutation_id : String) : Nil
  spawn(name: name) do
    outcome : ClusterLockOutcome? = nil
    begin
      with_db do |db|
        db.exec("SELECT set_config('application_name', $1, false)", name)
        db.exec("SET lock_timeout = '5s'")
        db.exec("SET statement_timeout = '15s'")
        begin
          outcome = Facet::Audit::Rollback.call(
            db, mutation_id, Facet::RBAC::AuthContext.system,
            scope: Facet::Audit::Rollback::Scope::Cluster,
          )
        ensure
          db.exec("RESET application_name")
          db.exec("RESET lock_timeout")
          db.exec("SET statement_timeout = #{Facet::Database.statement_timeout_ms || 0}")
        end
      end
    rescue ex
      outcome = ex
    end
    done.send(outcome.as(ClusterLockOutcome))
  end
end

private def cluster_lock_wait(db : DB::Connection, app_name : String, done : Channel(ClusterLockOutcome)) : Nil
  deadline = Time.utc + 10.seconds
  loop do
    waiting = db.query_one(
      "SELECT COUNT(*) FROM pg_stat_activity WHERE datname = current_database() " \
      "AND application_name = $1 AND wait_event_type = 'Lock'",
      app_name, as: Int64) > 0
    return if waiting

    select
    when outcome = done.receive
      raise "cluster rollback finished before its lock wait: #{outcome.inspect}"
    when timeout 10.milliseconds
    end
    raise "timed out waiting for the cluster rollback lock" if Time.utc >= deadline
  end
end

private def cluster_lock_receive(done : Channel(ClusterLockOutcome)) : ClusterLockOutcome
  select
  when outcome = done.receive
    outcome
  when timeout 20.seconds
    raise "timed out waiting for the cluster rollback result"
  end
end

private def cluster_lock_expect_locked(db : DB::Connection, domain : String, row : NamedTuple(doc_type: String, id: String)) : Nil
  expect_raises(PQ::PQError) do
    db.query_one(
      "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE NOWAIT",
      domain, row[:doc_type], row[:id], as: Int32)
  end
end

describe "Audit::Rollback cluster locking", tags: "db" do
  it "uses one root-first order for concurrent clusters with shared ancestors" do
    with_temp_doctype("clusterlock") do |db, domain, _root|
      ensure_domain(db, domain)
      fixture = cluster_lock_fixture(db, domain)
      locker_pool = db_open
      locker = locker_pool.checkout
      first_done = Channel(ClusterLockOutcome).new(1)
      second_done = Channel(ClusterLockOutcome).new(1)
      begin
        locker.exec("BEGIN")
        locker.query_one(
          "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 FOR UPDATE",
          domain, fixture[:child_a][:doc_type], fixture[:child_a][:id], as: Int32).should eq(1)

        cluster_lock_spawn("cluster-lock-a", first_done, domain, fixture[:target_a])
        cluster_lock_wait(db, "cluster-lock-a", first_done)
        cluster_lock_expect_locked(db, domain, fixture[:root_a])

        cluster_lock_spawn("cluster-lock-b", second_done, domain, fixture[:target_c])
        cluster_lock_wait(db, "cluster-lock-b", second_done)
        locker.exec("COMMIT")

        first = cluster_lock_receive(first_done)
        second = cluster_lock_receive(second_done)
        first.should be_a(Facet::Audit::Rollback::ClusterResult)
        second.should be_a(Facet::Audit::Rollback::ClusterResult)
        first.as(Facet::Audit::Rollback::ClusterResult).documents.map(&.doc_id).sort!.should eq(fixture[:child_ids][0..1].sort)
        second.as(Facet::Audit::Rollback::ClusterResult).documents.map(&.doc_id).sort!.should eq(fixture[:child_ids][2..3].sort)
      ensure
        (locker.exec("ROLLBACK") rescue nil)
        locker.release
        locker_pool.close
      end
    end
  end
end
