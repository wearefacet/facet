# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"
require "json"
require "../src/metrics"
require "../src/metrics_collectors"
require "../src/http/server"
require "./support/http_helper"
require "./support/http_helpers"

HTTPTest.init

# Parses the value of one exposition series out of a rendered body.
private def metrics_collector_series_value(body : String, key : String) : Float64?
  body.each_line.find(&.starts_with?(key)).try(&.split(' ').last.to_f)
end

private def metrics_collector_scrape : String
  response = call_api(HTTP::Request.new("GET", "/metrics"))
  assert_http_status(response, 200)
  response.body
end

private def metrics_collector_insert_artifact(db, id : String, size : Int64, deleted : Bool = false) : Nil
  if deleted
    db.exec(
      "INSERT INTO artifacts (id, filename, mime_type, size, signature_sha256, path, deleted_at) " \
      "VALUES ($1, 'metrics.bin', 'application/octet-stream', $2, $3, $4, now())",
      id, size, "sha-#{id}", "path/#{id}",
    )
  else
    db.exec(
      "INSERT INTO artifacts (id, filename, mime_type, size, signature_sha256, path) " \
      "VALUES ($1, 'metrics.bin', 'application/octet-stream', $2, $3, $4)",
      id, size, "sha-#{id}", "path/#{id}",
    )
  end
end

private def metrics_collector_token(account_id : String) : String
  payload, _exp = Facet::IAM::JWT.build_access_payload(account_id, "fake-sid", "iam.Roles.admin")
  Facet::IAM::JWT.sign(payload, Facet::IAM::TokenEmitter.signing_key, "facet-1")
end

private def metrics_collector_config_with_event_url(original : Facet::Config, url : String) : Facet::Config
  Facet::Config.new(
    artifact_grant_secret: original.artifact_grant_secret,
    artifact: original.artifact,
    secrets: original.secrets,
    database: original.database,
    domains: original.domains,
    event: Facet::Event::Config.new(url: url),
    cache: Facet::Config::CacheConfig.new(staleness_ttl_s: 0),
  )
end

describe "Facet::MetricsCollectors", tags: ["db", "redis"] do
  describe "HTTP latency histogram" do
    it "observes non-excluded routes and skips /Ws and /metrics" do
      Facet::Metrics.reset

      call_api(HTTP::Request.new("GET", "/Healthcheck"))
      call_api(HTTP::Request.new("GET", "/no-such-prefix/metrics-histogram"))
      call_api(HTTP::Request.new("GET", "/Ws"))
      call_api(HTTP::Request.new("GET", "/metrics"))

      Facet::Metrics.histogram_count(
        "facet_http_request_duration_seconds", {"route" => "/Healthcheck"},
      ).should eq(1.0)
      Facet::Metrics.histogram_count(
        "facet_http_request_duration_seconds", {"route" => "other"},
      ).should eq(1.0)
      Facet::Metrics.histogram_count(
        "facet_http_request_duration_seconds", {"route" => "/Ws"},
      ).should eq(0.0)
      Facet::Metrics.histogram_count(
        "facet_http_request_duration_seconds", {"route" => "/metrics"},
      ).should eq(0.0)

      body = metrics_collector_scrape
      body.should contain("facet_http_request_duration_seconds_bucket{route=\"/Healthcheck\",le=\"")
      body.should contain("facet_http_request_duration_seconds_sum{route=\"/Healthcheck\"} ")
      body.should contain("facet_http_request_duration_seconds_count{route=\"/Healthcheck\"} 1\n")
    end
  end

  describe "active accounts" do
    key = Facet::MetricsCollectors::ActiveAccounts::KEY

    before_each do
      Facet::MetricsCollectors::ActiveAccounts.reset!
      with_redis(&.del(key))
    end

    it "throttles touches, skips anonymous/system and counts active-account windows" do
      # throttles touches to one ZADD per account per 60 seconds
      account_id = "acct_throttle_#{unique_suffix}"
      Facet::MetricsCollectors::ActiveAccounts.touch(account_id)

      with_redis do |r|
        r.zscore(key, account_id).should_not be_nil
        # A second touch inside the window must not overwrite the score.
        r.zadd(key, 42_i64, account_id)
      end

      Facet::MetricsCollectors::ActiveAccounts.touch(account_id)
      with_redis { |r| r.zscore(key, account_id).to_s.should eq("42") }

      # never touches anonymous or system identities
      Facet::MetricsCollectors.reset!
      with_redis(&.del(key))
      Facet::MetricsCollectors::ActiveAccounts.touch("anonymous")
      Facet::MetricsCollectors::ActiveAccounts.touch("system")
      with_redis(&.zcard(key)).should eq(0)

      # records an account when AuthHandler resolves a request context
      Facet::MetricsCollectors.reset!
      with_redis(&.del(key))
      account_id = ""
      with_db { |db| account_id = create_test_account(db, email: "metrics-touch@example.test") }
      token = metrics_collector_token(account_id)

      Facet::HTTP::AuthHandler.enabled = true
      begin
        request = HTTP::Request.new("GET", "/Api/iam/me", headers: HTTP::Headers{
          "Cookie"           => "auth_token=#{token}",
          "X-Requested-With" => "XMLHttpRequest",
        })
        response = call_api(request)
        assert_http_status(response, 200)
      ensure
        Facet::HTTP::AuthHandler.enabled = false
      end

      with_redis { |r| r.zscore(key, account_id).should_not be_nil }

      # counts the windows and trims entries older than 7 days
      Facet::MetricsCollectors.reset!
      with_redis(&.del(key))
      now = Time.utc.to_unix.to_i64
      with_redis do |r|
        r.zadd(key, now - 60, "acct_window_5m")
        r.zadd(key, now - 3600, "acct_window_1h")
        r.zadd(key, now - 2 * 86_400, "acct_window_2d")
        r.zadd(key, now - 8 * 86_400, "acct_window_8d")
      end

      Facet::MetricsCollectors::ActiveAccounts.reset!
      body = metrics_collector_scrape

      metrics_collector_series_value(body, "facet_active_accounts{window=\"5m\"}").should eq(1.0)
      metrics_collector_series_value(body, "facet_active_accounts{window=\"1d\"}").should eq(2.0)
      metrics_collector_series_value(body, "facet_active_accounts{window=\"7d\"}").should eq(3.0)
      with_redis { |r| r.zscore(key, "acct_window_8d").should be_nil }

      # does not fail a request when Redis is unreachable
      Facet::MetricsCollectors.reset!
      with_redis(&.del(key))
      account_id = ""
      with_db { |db| account_id = create_test_account(db, email: "metrics-touch-dead@example.test") }
      token = metrics_collector_token(account_id)

      original = Facet::Config.instance
      begin
        Facet::Config.instance = metrics_collector_config_with_event_url(original, "redis://127.0.0.1:1/0")
        Facet::MetricsCollectors::ActiveAccounts.reset!
        Facet::HTTP::AuthHandler.enabled = true
        begin
          request = HTTP::Request.new("GET", "/Api/iam/me", headers: HTTP::Headers{
            "Cookie"           => "auth_token=#{token}",
            "X-Requested-With" => "XMLHttpRequest",
          })
          response = call_api(request)
          assert_http_status(response, 200)
        ensure
          Facet::HTTP::AuthHandler.enabled = false
        end
      ensure
        Facet::Config.instance = original
      end

      # keeps the last value and counts the error when a collector fails
      Facet::MetricsCollectors.reset!
      with_redis(&.del(key))
      now = Time.utc.to_unix.to_i64
      with_redis { |r| r.zadd(key, now - 10, "acct_fail_probe") }

      Facet::MetricsCollectors::ActiveAccounts.reset!
      good = metrics_collector_scrape
      metrics_collector_series_value(good, "facet_active_accounts{window=\"5m\"}").should eq(1.0)

      original = Facet::Config.instance
      begin
        Facet::Config.instance = metrics_collector_config_with_event_url(original, "redis://127.0.0.1:1/0")
        Facet::MetricsCollectors::ActiveAccounts.expire_cache!
        before_errors = Facet::Metrics.value(
          "facet_metrics_collect_errors_total", {"collector" => "active_accounts"},
        )

        body = metrics_collector_scrape
        metrics_collector_series_value(body, "facet_active_accounts{window=\"5m\"}").should eq(1.0)
        Facet::Metrics.value(
          "facet_metrics_collect_errors_total", {"collector" => "active_accounts"},
        ).should be > before_errors
      ensure
        Facet::Config.instance = original
      end

    end
  end

  describe "artifacts" do
    before_each do
      with_db { |db| db.exec("TRUNCATE artifact_references, artifact_grants, artifact_owners, artifacts RESTART IDENTITY CASCADE") }
    end

    it "counts artifacts and caches the result inside the TTL" do
      # ignores soft-deleted rows
      with_db do |db|
        metrics_collector_insert_artifact(db, "metrics_live_1", 100_i64)
        metrics_collector_insert_artifact(db, "metrics_live_2", 50_i64)
        metrics_collector_insert_artifact(db, "metrics_deleted", 999_i64, deleted: true)
      end

      body = metrics_collector_scrape
      metrics_collector_series_value(body, "facet_artifact_bytes").should eq(150.0)
      metrics_collector_series_value(body, "facet_artifacts").should eq(2.0)

      # caches the result inside the TTL
      Facet::MetricsCollectors.reset!
      with_db { |db| db.exec("TRUNCATE artifact_references, artifact_grants, artifact_owners, artifacts RESTART IDENTITY CASCADE") }
      db_truncate_mutations
      Facet::Doctype::DefinitionStore.cache.clear
      Facet::Grants::Registry.mark_stale
      Fiber.current.auth_context = nil
      with_db { |db| metrics_collector_insert_artifact(db, "metrics_cache_1", 100_i64) }
      first = metrics_collector_scrape
      metrics_collector_series_value(first, "facet_artifact_bytes").should eq(100.0)

      with_db { |db| metrics_collector_insert_artifact(db, "metrics_cache_2", 25_i64) }
      second = metrics_collector_scrape
      metrics_collector_series_value(second, "facet_artifact_bytes").should eq(100.0)
      metrics_collector_series_value(second, "facet_artifacts").should eq(1.0)

    end
  end

  describe "static gauges" do
    after_each { Facet::WriteLimiter.reset }

    it "renders static gauges, write limits and valid exposition metadata" do
      # renders build info, process start, heap, and zero write-limit gauges when disabled
      Facet::WriteLimiter.reset
      Facet::Metrics.reset
      body = metrics_collector_scrape

      body.should contain(
        "facet_build_info{commit=\"#{FACET_GIT_COMMIT}\",version=\"#{FACET_VERSION}\"} 1",
      )
      body.should contain("facet_process_start_time_seconds ")
      body.should contain("facet_gc_heap_bytes ")
      body.should contain("facet_gc_heap_free_bytes ")
      body.should contain("facet_gc_heap_max_bytes ")

      metrics_collector_series_value(body, "facet_write_limit_rate{class=\"interactive\"}").should eq(0.0)
      metrics_collector_series_value(body, "facet_write_limit_rate{class=\"bulk\"}").should eq(0.0)
      metrics_collector_series_value(body, "facet_write_limit_burst{class=\"interactive\"}").should eq(0.0)
      metrics_collector_series_value(body, "facet_write_limit_burst{class=\"bulk\"}").should eq(0.0)
      metrics_collector_series_value(body, "facet_write_limit_replicas").should eq(0.0)
      metrics_collector_series_value(body, "facet_write_limit_max_concurrency").should eq(0.0)

      # renders the effective per-pod write-limit values when enabled
      Facet::WriteLimiter.reset
      Facet::WriteLimiter.configure(
        Facet::WriteLimiter::Config.new(
          rate: 20.0,
          burst: 10,
          bulk_rate: 8.0,
          bulk_burst: 4,
          max_concurrency: 7,
          replicas: 2,
        ),
      )
      Facet::Metrics.reset
      body = metrics_collector_scrape

      metrics_collector_series_value(body, "facet_write_limit_rate{class=\"interactive\"}").should eq(10.0)
      metrics_collector_series_value(body, "facet_write_limit_rate{class=\"bulk\"}").should eq(4.0)
      metrics_collector_series_value(body, "facet_write_limit_burst{class=\"interactive\"}").should eq(10.0)
      metrics_collector_series_value(body, "facet_write_limit_burst{class=\"bulk\"}").should eq(4.0)
      metrics_collector_series_value(body, "facet_write_limit_replicas").should eq(2.0)
      metrics_collector_series_value(body, "facet_write_limit_max_concurrency").should eq(7.0)

      # renders valid exposition 0.0.4 with one HELP/TYPE pair per name and sorted names
      Facet::WriteLimiter.reset
      Facet::Metrics.inc("facet_spec_exposition_total", {"kind" => "a"})
      Facet::Metrics.histogram_observe(
        "facet_http_request_duration_seconds", 0.01, {"route" => "/Healthcheck"},
      )
      body = metrics_collector_scrape

      help_names = [] of String
      type_names = [] of String
      body.each_line do |line|
        if line.starts_with?("# HELP ")
          help_names << line.split(' ')[2]
        elsif line.starts_with?("# TYPE ")
          type_names << line.split(' ')[2]
        end
      end

      help_names.should eq(type_names)
      help_names.should eq(help_names.uniq)
      help_names.should eq(help_names.sort)
      help_names.should contain("facet_build_info")
      help_names.should contain("facet_active_accounts")
      help_names.should contain("facet_artifact_bytes")
      help_names.should contain("facet_artifacts")

    end
  end
end
