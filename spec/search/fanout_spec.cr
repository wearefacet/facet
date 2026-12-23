# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "kemal"
require "uri"
require "../spec_helper"
require "../../src/http/server"
require "../../src/document"
require "../support/http_helper"
require "../support/http_helpers"

HTTPTest.init

# The app-wide fan-out: readable domains grouped by their routed database
# (`Database.group_by_database`), one statement per group, merged and
# re-ranked in Crystal.
#
# The grouping examples point both entries at the worker database URL but
# route the split domain to its own entry — one physical database, two
# distinct pools. The routed regression uses a second physical database.
# `after_each` restores the suite setup the way the cluster specs do.

private def build_fanout_cluster(url : String, split_domain : String) : Facet::Database::ClusterConfig
  Facet::Database::ClusterConfig.new(
    databases: [
      Facet::Database::ClusterDatabase.new(name: "fanout_main", url: url, resources: ["*"]),
      Facet::Database::ClusterDatabase.new(name: "fanout_secondary", url: url, resources: [split_domain]),
    ],
  )
end

private def fanout_distinct_replica_url(url : String) : String
  uri = URI.parse(url)
  params = URI::Params.parse(uri.query || "")
  params["application_name"] = "facet_search_replica_spec"
  uri.query = params.to_s
  uri.to_s
end

private def create_fanout_doc(domain : String, doctype : String, name : String) : String
  with_db do |db|
    create_fanout_doc_on(db, domain, doctype, name)
  end
end

private def create_fanout_doc_on(db : DB::Connection, domain : String, doctype : String, name : String, owner_id : String? = nil) : String
  content = {"name" => JSON::Any.new(name)}
  content["owner_id"] = JSON::Any.new(owner_id) if owner_id
  result = Facet::Document::Create.call(
    db, domain, doctype, content.to_json, Facet::RBAC::AuthContext.system
  )
  result.should be_a(Facet::Document::Create::Result)
  result.as(Facet::Document::Create::Result).projection.id
end

private def create_fanout_definition(db : DB::Connection, domain : String, doctype : String, scoped : Bool = false) : Nil
  ensure_domain(db, domain)
  definition = if scoped
                 %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true,
                    "display_name": "{{ name }}", "search": "{{ name }}",
                    "fields": {"name": {"type": "string"}, "owner_id": {"type": "string"}},
                    "scopes": {"mine": {"where": {"owner_id": "$self"}}}})
               else
                 %({"doctype": "#{doctype}", "domain": "#{domain}", "aggregate_root": true,
                    "display_name": "{{ name }}", "search": "{{ name }}",
                    "fields": {"name": {"type": "string"}}})
               end
  result = Facet::Document::Create.call(db, "core", "DocType", definition, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
end

private def create_fanout_definition_json(db : DB::Connection, domain : String, definition : String) : Nil
  ensure_domain(db, domain)
  result = Facet::Document::Create.call(db, "core", "DocType", definition, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
end

private def create_fanout_json_doc(db : DB::Connection, domain : String, doctype : String, content : String) : String
  result = Facet::Document::Create.call(db, domain, doctype, content, Facet::RBAC::AuthContext.system)
  result.should be_a(Facet::Document::Create::Result)
  result.as(Facet::Document::Create::Result).projection.id
end

private def fanout_admin_url : String
  uri = URI.parse(ENV.fetch("DATABASE_URL"))
  uri.path = "/postgres"
  uri.to_s
end

private def fanout_database_url(database : String) : String
  uri = URI.parse(ENV.fetch("DATABASE_URL"))
  uri.path = "/#{database}"
  uri.to_s
end

private def drop_fanout_database(database : String) : Nil
  DB.open(fanout_admin_url) do |db|
    db.exec(
      "SELECT pg_terminate_backend(pg_stat_activity.pid) " \
      "FROM pg_stat_activity WHERE pg_stat_activity.datname = $1 AND pid <> pg_backend_pid()",
      database,
    )
    db.exec(%(DROP DATABASE IF EXISTS "#{database}"))
  end
end

private def create_fanout_database(database : String) : Nil
  DB.open(fanout_admin_url) do |db|
    db.exec(%(CREATE DATABASE "#{database}" TEMPLATE "#{TEMPLATE_DB}"))
  end
end

describe "Search app-wide fan-out", tags: "db" do
  after_each do
    # Restore the suite setup — configured timeout + session tuning — for
    # every example that follows.
    init_suite_database_pool
  end

  it "groups domains by their routed database entry" do
    url = ENV.fetch("DATABASE_URL")
    main_domain = "dm#{unique_suffix}"
    split_domain = "ds#{unique_suffix}"
    with_db { |db| ensure_domain(db, main_domain) }
    with_db { |db| ensure_domain(db, split_domain) }

    Facet::Database.init(build_fanout_cluster(url, split_domain))
    groups = Facet::Database.group_by_database([main_domain, split_domain])
    # `main` resolves through the `*` entry, the split domain through its
    # own entry — two groups, input order preserved.
    groups.should eq([[main_domain], [split_domain]])
  end

  it "yields one group for every resource on a single-pool config" do
    url = ENV.fetch("DATABASE_URL")
    Facet::Database.init(build_fanout_cluster(url, "unused"))
    domains = (1..3).map { "dq#{unique_suffix}" }
    # Everything unrouted resolves through the `*` entry — one group.
    Facet::Database.group_by_database(domains).should eq([domains])
  end

  it "reads routed documents with one-connection pools and outer pins" do
    core_url = ENV.fetch("DATABASE_URL")
    main_domain = "dm#{unique_suffix}"
    split_domain = "ds#{unique_suffix}"
    main_dt = "M#{unique_suffix}"
    split_dt = "S#{unique_suffix}"
    account = "acc_#{unique_suffix}"
    scratch_db = "facet_test_search_#{Process.pid}_#{unique_suffix}"
    scratch_url = fanout_database_url(scratch_db)
    drop_fanout_database(scratch_db)

    begin
      create_fanout_database(scratch_db)
      with_db do |db|
        create_fanout_definition(db, main_domain, main_dt, scoped: true)
        create_fanout_definition(db, split_domain, split_dt, scoped: true)
      end

      routed_id = DB.open(scratch_url) do |db|
        db.using_connection do |conn|
          create_fanout_definition(conn, split_domain, split_dt, scoped: true)
          doc_id = create_fanout_doc_on(conn, split_domain, split_dt, "Routed Zed", owner_id: account)
          # Keep the definition only on the control-plane database.
          conn.exec(
            "DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
            "#{split_domain}.#{split_dt}",
          )
          doc_id
        end
      end
      Facet::Doctype::DefinitionStore.cache.clear

      Facet::Database.init(Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(
            name: "fanout_core", url: core_url, resources: ["*"],
            max_pool_size: 1, checkout_timeout_s: 0.05
          ),
          Facet::Database::ClusterDatabase.new(
            name: "fanout_routed", url: scratch_url, resources: [split_domain],
            initial_pool_size: 0, max_pool_size: 1, checkout_timeout_s: 0.05
          ),
        ],
      ))

      routed_pins = [] of String?
      Facet::Database.setup_connection do |conn|
        next unless conn.query_one("SELECT current_database()", as: String) == scratch_db
        routed_pins << Fiber.current.db_ro.try(&.database)
        routed_pins << Fiber.current.db_rw.try(&.database)
      end

      permissions = [
        Facet::RBAC::Permission.new(action: "read", domain: main_domain, path: [main_dt], scope: ["$mine"]),
        Facet::RBAC::Permission.new(action: "read", domain: split_domain, path: [split_dt], scope: ["$mine"]),
      ]
      auth = Facet::RBAC::AuthContext.authenticated(
        account,
        Facet::RBAC::ActiveRole.new(
          role_id: "fanout_scoped_reader",
          visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
          permissions: permissions,
        ),
      )
      domain_page = Facet::Search::Query.domain_page("routed zed", split_domain, auth)
      domain_page.not_nil!.hits.map(&.id).should contain(routed_id)
      app_page = Facet::Search::Query.app_page("routed zed", auth)
      app_page.hits.map(&.id).should contain(routed_id)

      routed_pins.should_not be_empty
      routed_pins.each(&.should(be_nil))

      # An outer non-core pin must not supply metadata or redirect data reads.
      Facet::Database.with_db(:read_only, split_domain) do
        non_core_domain_page = Facet::Search::Query.domain_page("routed zed", split_domain, auth)
        non_core_domain_page.not_nil!.hits.map(&.id).should contain(routed_id)
        non_core_app_page = Facet::Search::Query.app_page("routed zed", auth)
        non_core_app_page.hits.map(&.id).should contain(routed_id)
      end

      # An outer core pin must not redirect either routed search.
      Facet::Database.with_db(:read_only, "core") do
        outer_domain_page = Facet::Search::Query.domain_page("routed zed", split_domain, auth)
        outer_domain_page.not_nil!.hits.map(&.id).should contain(routed_id)
        outer_app_page = Facet::Search::Query.app_page("routed zed", auth)
        outer_app_page.hits.map(&.id).should contain(routed_id)
      end
    ensure
      Facet::Database.close
      drop_fanout_database(scratch_db)
    end
  end

  it "resolves context-set source rows on the routed database" do
    core_url = ENV.fetch("DATABASE_URL")
    domain = "ctx#{unique_suffix}"
    account = "acc_#{unique_suffix}"
    client_user_dt = "ClientUser"
    client_dt = "Client"
    scratch_db = "facet_test_search_context_#{Process.pid}_#{unique_suffix}"
    scratch_url = fanout_database_url(scratch_db)
    drop_fanout_database(scratch_db)

    begin
      create_fanout_database(scratch_db)
      client_user_definition = %({
        "doctype": "#{client_user_dt}", "domain": "#{domain}", "aggregate_root": true,
        "display_name": "{{ name }}", "search": "{{ name }}",
        "fields": {
          "name": {"type": "string"},
          "account_id": {"type": "string"},
          "client_id": {"type": "string"}
        }
      })
      client_definition = %({
        "doctype": "#{client_dt}", "domain": "#{domain}", "aggregate_root": true,
        "display_name": "{{ name }}", "search": "{{ name }}",
        "fields": {"name": {"type": "string"}, "client_id": {"type": "string"}},
        "scopes": {"mine": {"where": {"client_id": "$client_ids"}}}
      })

      context_content = %({"context_sets": {
        "client_ids": {
          "from": "#{client_user_dt}", "select": "client_id",
          "where": {"account_id": "$self"}
        },
        "client_ids_via_dependency": {
          "from": "#{client_dt}", "select": "client_id",
          "where": {"client_id": "$client_ids"}
        }
      }})
      with_db do |db|
        Facet::Mutation::Client.create(
          db, "core", "Domain",
          doc_id: domain,
          content: context_content,
          actioner_id: "system",
        )
        create_fanout_definition_json(db, domain, client_user_definition)
        create_fanout_definition_json(db, domain, client_definition)
      end

      routed_id = DB.open(scratch_url) do |db|
        db.using_connection do |conn|
          Facet::Mutation::Client.create(
            conn, "core", "Domain",
            doc_id: domain,
            content: context_content,
            actioner_id: "system",
          )
          create_fanout_definition_json(conn, domain, client_user_definition)
          create_fanout_definition_json(conn, domain, client_definition)
          create_fanout_json_doc(conn, domain, client_user_dt, %({
            "name": "Membership", "account_id": "#{account}", "client_id": "client-1"
          }))
          doc_id = create_fanout_json_doc(conn, domain, client_dt, %({
            "name": "Routed Context Client", "client_id": "client-1"
          }))
          # Keep both definitions and the context definition on core only.
          conn.exec(
            "DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
            "#{domain}.#{client_user_dt}",
          )
          conn.exec(
            "DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND id = $1",
            "#{domain}.#{client_dt}",
          )
          conn.exec(
            "UPDATE projections SET content = '{}'::jsonb " \
            "WHERE domain = 'core' AND doc_type = 'Domain' AND id = $1",
            domain,
          )
          doc_id
        end
      end
      Facet::Doctype::DefinitionStore.cache.clear

      Facet::Database.init(Facet::Database::ClusterConfig.new(
        databases: [
          Facet::Database::ClusterDatabase.new(name: "context_core", url: core_url, resources: ["*"]),
          Facet::Database::ClusterDatabase.new(
            name: "context_routed", url: scratch_url, resources: [domain], initial_pool_size: 0
          ),
        ],
      ))

      permission = Facet::RBAC::Permission.new(
        action: "read", domain: domain, path: [client_dt], scope: ["$mine"]
      )
      auth = Facet::RBAC::AuthContext.authenticated(
        account,
        Facet::RBAC::ActiveRole.new(
          role_id: "context_routed_reader",
          visible_tags: Facet::RBAC::ActiveRole::DEFAULT_VISIBLE_TAGS,
          permissions: [permission],
        ),
      )

      domain_page = Facet::Search::Query.domain_page("routed context", domain, auth)
      domain_page.not_nil!.hits.map(&.id).should contain(routed_id)
      app_page = Facet::Search::Query.app_page("routed context", auth)
      app_page.hits.map(&.id).should contain(routed_id)

      # Context metadata must also ignore an outer non-core pin.
      Facet::Database.with_db(:read_only, domain) do
        outer_domain_page = Facet::Search::Query.domain_page("routed context", domain, auth)
        outer_domain_page.not_nil!.hits.map(&.id).should contain(routed_id)
        outer_app_page = Facet::Search::Query.app_page("routed context", auth)
        outer_app_page.hits.map(&.id).should contain(routed_id)
      end
    ensure
      Facet::Database.close
      drop_fanout_database(scratch_db)
    end
  end

  it "recovers search reads when the degraded fallback pool is full" do
    Fiber.current.primary_required = false
    url = ENV.fetch("DATABASE_URL")
    domain = "recover#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| create_fanout_definition(db, domain, doctype) }
    doc_id = create_fanout_doc(domain, doctype, "Recovery Zed")

    Facet::Database.init(Facet::Database::ClusterConfig.new(
      databases: [
        Facet::Database::ClusterDatabase.new(
          name: "search_recovery_main",
          url: url,
          resources: ["*"],
          replica: Facet::Database::ClusterReplica.new(
            url: fanout_distinct_replica_url(url),
            initial_pool_size: 0,
            max_pool_size: 1,
            checkout_timeout_s: 0.05,
          ),
        ),
        Facet::Database::ClusterDatabase.new(
          name: "search_recovery_outer",
          url: url,
          resources: ["outer"],
        ),
      ],
    ))

    replica_pool = nil
    Facet::Database.each_pool do |database, role, pool|
      replica_pool = pool if database == "search_recovery_main" && role == "ro"
    end
    Facet::Database.each_replica_watermark do |_name, wm|
      wm.poll_once.should be_true
      wm.stop
      wm.trip("spec")
    end

    # Open the lazy fallback pool, then hold both of its connections.
    Facet::Database.with_independent_connection(:read_only, "core") do |db|
      db.query_one("SHOW transaction_read_only", as: String).should eq("on")
    end
    fallback = nil
    Facet::Database.each_pool do |database, role, pool|
      if database == "search_recovery_main" && role == "ro" && !pool.same?(replica_pool.not_nil!)
        fallback = pool
      end
    end

    held = [] of DB::Connection
    begin
      2.times { held << fallback.not_nil!.checkout }
      Facet::Database.with_resource_connection(:read_only, "outer") do |outer|
        outer_ro = Fiber.current.db_ro
        outer_rw = Fiber.current.db_rw
        outer_pid = outer.query_one("SELECT pg_backend_pid()", as: Int32)

        page = Facet::Search::Query.domain_page("recovery zed", domain, Facet::RBAC::AuthContext.system)
        page.not_nil!.hits.map(&.id).should contain(doc_id)

        # Every search checkout recovered independently. The outer pins and
        # their backend stay unchanged.
        Fiber.current.db_ro.should eq(outer_ro)
        Fiber.current.db_rw.should eq(outer_rw)
        outer.query_one("SELECT pg_backend_pid()", as: Int32).should eq(outer_pid)
      end
    ensure
      held.each(&.release)
    end
  end

  it "runs search sequentially on a pool with one connection" do
    url = ENV.fetch("DATABASE_URL")
    domain = "single#{unique_suffix}"
    doctype = "T#{unique_suffix}"
    with_db { |db| create_fanout_definition(db, domain, doctype) }
    doc_id = create_fanout_doc(domain, doctype, "Single Pool Zed")

    Facet::Database.init(Facet::Database::ClusterConfig.new(
      databases: [
        Facet::Database::ClusterDatabase.new(
          name: "single_pool", url: url, resources: ["*"],
          initial_pool_size: 1, max_pool_size: 1, checkout_timeout_s: 0.05
        ),
      ],
    ))

    auth = Facet::RBAC::AuthContext.system
    domain_page = Facet::Search::Query.domain_page("single pool", domain, auth)
    domain_page.not_nil!.hits.map(&.id).should contain(doc_id)
    app_page = Facet::Search::Query.app_page("single pool", auth)
    app_page.hits.map(&.id).should contain(doc_id)
  end

  it "merges hits from both entries in rank order" do
    url = ENV.fetch("DATABASE_URL")
    main_domain = "dm#{unique_suffix}"
    split_domain = "ds#{unique_suffix}"
    main_dt = "M#{unique_suffix}"
    split_dt = "S#{unique_suffix}"

    with_db { |db| ensure_domain(db, main_domain) }
    with_db { |db| ensure_domain(db, split_domain) }
    with_db do |db|
      main_defn = %({"doctype": "#{main_dt}", "domain": "#{main_domain}", "aggregate_root": true,
                     "display_name": "{{ name }}", "search": "{{ name }}",
                     "fields": {"name": {"type": "string"}}})
      split_defn = %({"doctype": "#{split_dt}", "domain": "#{split_domain}", "aggregate_root": true,
                      "display_name": "{{ name }}", "search": "{{ name }}",
                      "fields": {"name": {"type": "string"}}})
      Facet::Document::Create.call(db, "core", "DocType", main_defn, Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
      Facet::Document::Create.call(db, "core", "DocType", split_defn, Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Create::Result)
    end

    main_exact = create_fanout_doc(main_domain, main_dt, "Fanout Zed")
    create_fanout_doc(split_domain, split_dt, "Fanout Zed plus tail")
    split_exact = create_fanout_doc(split_domain, split_dt, "Fanout Zed Two")
    create_fanout_doc(main_domain, main_dt, "Unrelated Row")

    Facet::Database.init(build_fanout_cluster(url, split_domain))
    resp = call_api(HTTP::Request.new(
      "GET", "/Api/search?q=fanout%20zed",
      headers: HTTP::Headers{"Content-Type" => "application/json"},
    ))
    assert_http_status(resp, 200)

    body = parse_body(resp)
    body["meta"]["scope"].as_s.should eq("app")
    groups = body["data"].as_a
    # Both routed databases contributed; each group carries its domain so
    # the client can qualify group headers when escalated.
    groups.map(&.["domain"].as_s).uniq!.sort.should eq([main_domain, split_domain].sort)
    hits = groups.flat_map(&.["hits"].as_a)
    # The exact main-domain label ranks first across the merge.
    hits.first["id"].as_s.should eq(main_exact)
    hits.map(&.["id"].as_s).should contain(split_exact)
  end
end
