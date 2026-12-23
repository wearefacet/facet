# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Specs for the duplicate-registration guard on the doctype create path
# (B-07). A repeated POST /Api/core/DocType for the same (domain, doctype)
# must answer 409 without appending a second `create` mutation; the first
# registration keeps its 201.

require "../spec_helper"
require "json"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

private def doctype_body(domain : String, doctype : String) : String
  %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
     "aggregate_root": true, "search": "{{ name }}",
     "fields": {"name": {"type": "string", "required": true}}})
end

private def count_create_mutations(db, doc_id : String) : Int64
  db.query_one(
    "SELECT COUNT(*) FROM mutations WHERE domain = 'core' AND doc_type = 'DocType' AND doc_id = $1 AND action = 'create'",
    doc_id,
    as: Int64,
  )
end

private def dup_create_lock_wait_count(db : DB::Connection, app_name : String) : Int64
  db.query_one(
    "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() " \
    "AND application_name = $1 AND wait_event_type = 'Lock'",
    app_name, as: Int64)
end

private def dup_create_wait_for_lockers(
  db : DB::Connection,
  app_name : String,
  done_a : Channel(String),
  done_b : Channel(String),
  description : String,
) : Nil
  deadline = Time.utc + 10.seconds
  loop do
    return if dup_create_lock_wait_count(db, app_name) >= 2
    select
    when outcome = done_a.receive
      raise "#{description}: worker A finished before its lock wait: #{outcome}"
    when outcome = done_b.receive
      raise "#{description}: worker B finished before its lock wait: #{outcome}"
    when timeout 10.milliseconds
    end
    raise "Timed out waiting for #{description}" if Time.utc >= deadline
  end
end

private def dup_create_receive(done : Channel(String), description : String) : String
  select
  when outcome = done.receive
    outcome
  when timeout 20.seconds
    raise "Timed out waiting for #{description}"
  end
end

describe "Doctype::Create duplicate registration", tags: "db" do
  it "returns 201 on the first registration" do
    with_db do |db|
      ensure_domain(db, "dupdom")
      resp = create_doctype_http(doctype_body("dupdom", "Alpha#{unique_suffix}"))
      assert_http_status(resp, 201)
    end
  end

  it "rejects a repeated registration with 409 and names the existing pair" do
    doctype = "Widget#{unique_suffix}"
    doc_id = "dupdom.#{doctype}"

    with_db do |db|
      ensure_domain(db, "dupdom")
      resp = create_doctype_http(doctype_body("dupdom", doctype))
      assert_http_status(resp, 201)
    end

    with_db do |_db|
      resp = create_doctype_http(doctype_body("dupdom", doctype))
      assert_http_status(resp, 409)
      body = JSON.parse(resp.body)
      body["error"].as_s.should eq("Doctype '#{doc_id}' already exists")
    end
  end

  it "leaves a single create mutation in the audit trail" do
    doctype = "Widget#{unique_suffix}"
    doc_id = "dupdom.#{doctype}"

    with_db do |db|
      ensure_domain(db, "dupdom")
      create_doctype_http(doctype_body("dupdom", doctype))
      count_create_mutations(db, doc_id).should eq(1)
    end

    with_db do |db|
      resp = create_doctype_http(doctype_body("dupdom", doctype))
      assert_http_status(resp, 409)
      count_create_mutations(db, doc_id).should eq(1)
    end
  end

  it "returns the 409 ServiceError from the service call as well" do
    doctype = "Widget#{unique_suffix}"
    doc_id = "dupdom.#{doctype}"
    body = doctype_body("dupdom", doctype)

    with_db do |db|
      ensure_domain(db, "dupdom")
      Facet::Doctype::Create.call(db, "core", "DocType", body).should be_a(Facet::Doctype::Create::Result)

      dup = Facet::Doctype::Create.call(db, "core", "DocType", body)
      dup.should be_a(Facet::ServiceError)
      err = dup.as(Facet::ServiceError)
      err.status.should eq(409)
      err.message.should eq("Doctype '#{doc_id}' already exists")

      count_create_mutations(db, doc_id).should eq(1)
    end
  end

  it "returns one 409 and one create mutation for concurrent registrations" do
    doctype = "Concurrent#{unique_suffix}"
    doc_id = "dupdom.#{doctype}"
    body = doctype_body("dupdom", doctype)

    with_db do |db|
      ensure_domain(db, "dupdom")

      blocker_pool = db_open
      blocker = blocker_pool.checkout
      done_a = Channel(String).new(1)
      done_b = Channel(String).new(1)
      app_name = "dup-create-#{unique_suffix(6)}"
      begin
        blocker.exec("BEGIN")
        blocker.query_one(
          "SELECT 1 FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1 FOR UPDATE",
          "dupdom", as: Int32).should eq(1)

        spawn do
          outcome = begin
            Facet::Database.with_db(:read_write) do |conn|
              conn.exec("SELECT set_config('application_name', $1, false)", app_name)
              case result = Facet::Doctype::Create.call(conn, "core", "DocType", body)
              when Facet::Doctype::Create::Result then "created"
              when Facet::ServiceError            then "error #{result.status}: #{result.message}"
              else                                     "unexpected"
              end
            end
          rescue ex
            "exception #{ex.class}: #{ex.message}"
          end
          done_a.send(outcome)
        end

        spawn do
          outcome = begin
            Facet::Database.with_db(:read_write) do |conn|
              conn.exec("SELECT set_config('application_name', $1, false)", app_name)
              case result = Facet::Doctype::Create.call(conn, "core", "DocType", body)
              when Facet::Doctype::Create::Result then "created"
              when Facet::ServiceError            then "error #{result.status}: #{result.message}"
              else                                     "unexpected"
              end
            end
          rescue ex
            "exception #{ex.class}: #{ex.message}"
          end
          done_b.send(outcome)
        end

        dup_create_wait_for_lockers(db, app_name, done_a, done_b, "the concurrent create lock waits")
        blocker.exec("COMMIT")

        outcomes = [
          dup_create_receive(done_a, "the first create"),
          dup_create_receive(done_b, "the second create"),
        ]
        outcomes.count("created").should eq(1)
        outcomes.count(&.starts_with?("error 409:")).should eq(1)
        count_create_mutations(db, doc_id).should eq(1)
      ensure
        (blocker.exec("ROLLBACK") rescue nil)
        blocker.close
        blocker_pool.close
      end
    end
  end

  it "keeps a different doctype in the same domain registrable after a 409" do
    doctype = "Widget#{unique_suffix}"

    with_db do |db|
      ensure_domain(db, "dupdom")
      create_doctype_http(doctype_body("dupdom", doctype))
    end

    with_db do |_db|
      other = "Beta#{unique_suffix}"
      resp = create_doctype_http(doctype_body("dupdom", other))
      assert_http_status(resp, 201)
    end
  end
end
