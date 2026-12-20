# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./spec_helper"
require "log/spec"
require "file_utils"
require "process"
require "random/secure"
require "../src/config"

def build_config(host : String? = nil, domains : Facet::Config::DomainsConfig? = nil) : Facet::Config
  Facet::Config.new(
    artifact_grant_secret: "test-secret",
    host: host || "localhost:3000",
    domains: domains || Facet::Config::DomainsConfig.new,
    secrets: Facet::Secrets::Config.new(master_key: TEST_MASTER_KEY),
  )
end

def build_mfa_config_yaml(enforcement : String?) : YAML::Any
  if enforcement
    YAML.parse(<<-YAML
      event:
        url: "redis://localhost:6379/1"
      artifact_base_url: "http://localhost:3001"
      artifact_grant_secret: "test-grant-secret"
      artifact:
        storage:
          type: filesystem
          directory: tmp/uploads/test/store
      secrets:
        master_key: "#{TEST_MASTER_KEY}"
      iam:
        mfa:
          enforcement: "#{enforcement}"
      YAML
    )
  else
    YAML.parse(<<-YAML
      event:
        url: "redis://localhost:6379/1"
      artifact_base_url: "http://localhost:3001"
      artifact_grant_secret: "test-grant-secret"
      artifact:
        storage:
          type: filesystem
          directory: tmp/uploads/test/store
      secrets:
        master_key: "#{TEST_MASTER_KEY}"
      YAML
    )
  end
end

# Builds a full YAML document carrying an optional `database:` block.
def build_database_config_yaml(database_block : String = "") : YAML::Any
  YAML.parse(<<-YAML
    event:
      url: "redis://localhost:6379/1"
    artifact_base_url: "http://localhost:3001"
    artifact_grant_secret: "test-grant-secret"
    artifact:
      storage:
        type: filesystem
        directory: tmp/uploads/test/store
    secrets:
      master_key: "#{TEST_MASTER_KEY}"
    #{database_block}
    YAML
  )
end

# Builds a full YAML document carrying an `iam:` block (the block includes
# the `iam:` key itself so callers can shape nested sections freely).
def build_iam_config_yaml(iam_block : String) : YAML::Any
  YAML.parse(<<-YAML
    event:
      url: "redis://localhost:6379/1"
    artifact_base_url: "http://localhost:3001"
    artifact_grant_secret: "test-grant-secret"
    artifact:
      storage:
        type: filesystem
        directory: tmp/uploads/test/store
    secrets:
      master_key: "#{TEST_MASTER_KEY}"
    #{iam_block}
    YAML
  )
end

# Builds a full YAML document carrying an optional raw block (the block is
# spliced verbatim after the required sections, so callers can shape any
# top-level section; an empty block exercises the section-absent defaults).
def build_yaml_config(raw_block : String) : YAML::Any
  YAML.parse(<<-YAML
    event:
      url: "redis://localhost:6379/1"
    artifact_base_url: "http://localhost:3001"
    artifact_grant_secret: "test-grant-secret"
    artifact:
      storage:
        type: filesystem
        directory: tmp/uploads/test/store
    secrets:
      master_key: "#{TEST_MASTER_KEY}"
    #{raw_block}
    YAML
  )
end

# Builds a full YAML document carrying an optional `mail:` block (the
# block includes the `mail:` key itself so callers can shape the section
# freely; an empty block exercises the section-absent defaults).
def build_mail_config_yaml(mail_block : String = "") : YAML::Any
  YAML.parse(<<-YAML
    event:
      url: "redis://localhost:6379/1"
    artifact_base_url: "http://localhost:3001"
    artifact_grant_secret: "test-grant-secret"
    artifact:
      storage:
        type: filesystem
        directory: tmp/uploads/test/store
    secrets:
      master_key: "#{TEST_MASTER_KEY}"
    #{mail_block}
    YAML
  )
end

# Sets APP_ENV=production for the block and restores the previous value
# after — the config loader reads the environment at parse time.
def with_production_env(&)
  previous = ENV["APP_ENV"]?
  ENV["APP_ENV"] = "production"
  yield
ensure
  if previous
    ENV["APP_ENV"] = previous
  else
    ENV.delete("APP_ENV")
  end
end

# Sets FACET_CONFIG_FILE for the block, restoring the previous value (or
# its absence) after — the config resolver reads the variable at load
# time. Private: owned by this spec file (file-scoped def).
private def with_facet_config_file(path : String?, &) : Nil
  previous = ENV["FACET_CONFIG_FILE"]?
  if path
    ENV["FACET_CONFIG_FILE"] = path
  else
    ENV.delete("FACET_CONFIG_FILE")
  end
  yield
ensure
  if previous
    ENV["FACET_CONFIG_FILE"] = previous
  else
    ENV.delete("FACET_CONFIG_FILE")
  end
  Facet::Config.reset!
end

# Creates an isolated container root. The fake `facet` is `/bin/sh`, so the
# tests need no helper script file.
private def with_backend_entrypoint_sandbox(& : String ->) : Nil
  root = File.join(Dir.tempdir, "facet-backend-entrypoint-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)

  begin
    app = File.join(root, "app")
    Dir.mkdir_p(app)
    Dir.mkdir_p(File.join(root, "capture"))
    File.symlink("/bin/sh", File.join(app, "facet"))
    FileUtils.cp(
      File.expand_path("../docker/config.production.example.yml", __DIR__),
      File.join(app, "config.production.example.yml"),
    )
    yield root
  ensure
    FileUtils.rm_r(root) if Dir.exists?(root)
  end
end

# Runs the real entrypoint through `sh -c` after replacing the container
# paths with the sandbox paths. The inner shell captures only the two values
# that the entrypoint must pass to the application.
private def run_backend_entrypoint(root : String, facet_config_file : String? = nil, heap_cap : String? = nil) : NamedTuple(exit_code: Int32, output: String, cap: String?, config_file: String?)
  app = File.join(root, "app")
  capture = File.join(root, "capture")
  cap_path = File.join(capture, "cap")
  config_path = File.join(capture, "config")
  {cap_path, config_path}.each do |path|
    File.delete(path) if File.exists?(path)
  end

  script = File.read(File.expand_path("../docker/backend-entrypoint.sh", __DIR__))
    .gsub("/data/store", File.join(root, "data", "store"))
    .gsub("/app", app)
  unexpanded_commands = ["cd /app", "CONFIG_PATH=\"/app", "cp /app", "mkdir -p /data/store"]
  if unexpanded_commands.any? { |command| script.includes?(command) }
    raise "The entrypoint sandbox did not replace every container path"
  end

  child_env = {
    "APP_ENV"                => "production",
    "ENTRYPOINT_CAPTURE_DIR" => capture,
    "FACET_CONFIG_FILE"      => facet_config_file,
    "GC_MAXIMUM_HEAP_SIZE"   => heap_cap,
  } of String => String?
  capture_command = "printf '%s' \"${GC_MAXIMUM_HEAP_SIZE-}\" > \"$ENTRYPOINT_CAPTURE_DIR/cap\"; " \
                    "printf '%s' \"${FACET_CONFIG_FILE-}\" > \"$ENTRYPOINT_CAPTURE_DIR/config\""
  stdout_io = IO::Memory.new
  stderr_io = IO::Memory.new
  status = Process.run(
    "/bin/sh",
    ["-c", script, "backend-entrypoint", "-c", capture_command],
    env: child_env,
    chdir: root,
    output: stdout_io,
    error: stderr_io,
  )
  cap = File.exists?(cap_path) ? File.read(cap_path) : nil
  config_file = File.exists?(config_path) ? File.read(config_path) : nil
  {
    exit_code:   status.exit_code,
    output:      stdout_io.to_s + stderr_io.to_s,
    cap:         cap,
    config_file: config_file,
  }
end

module Facet
  describe Config do
    describe ".load" do
      it "raises when the config file for APP_ENV does not exist" do
        previous = ENV["APP_ENV"]?
        ENV["APP_ENV"] = "does-not-exist"
        begin
          message = /Missing config file for APP_ENV=does-not-exist/
          expect_raises(Exception, message) { Facet::Config.load }
        ensure
          if previous
            ENV["APP_ENV"] = previous
          else
            ENV.delete("APP_ENV")
          end
          Facet::Config.reset!
        end
      end

      it "prefers FACET_CONFIG_FILE over the default resolution" do
        file = File.tempfile("facet-config", ".yml")
        begin
          # A full minimal config with a distinctive marker value — the
          # loaded instance must come from this file, not from any
          # config.{APP_ENV}.yml next to the binary.
          file.puts <<-YAML
            event:
              url: "redis://localhost:6379/1"
            host: "facet-config-file-host:3000"
            artifact_base_url: "http://localhost:3001"
            artifact_grant_secret: "test-grant-secret"
            artifact:
              storage:
                type: filesystem
                directory: tmp/uploads/test/store
            secrets:
              master_key: "#{TEST_MASTER_KEY}"
          YAML
          file.flush

          with_facet_config_file(file.path) do
            # A default resolution would fail loud here — the explicit
            # path wins.
            previous = ENV["APP_ENV"]?
            ENV["APP_ENV"] = "does-not-exist"
            begin
              cfg = Facet::Config.load
              cfg.host.should eq("facet-config-file-host:3000")
            ensure
              if previous
                ENV["APP_ENV"] = previous
              else
                ENV.delete("APP_ENV")
              end
            end
          end
        ensure
          File.delete?(file.path)
        end
      end

      it "raises when FACET_CONFIG_FILE is set but the file is missing" do
        with_facet_config_file("/no/such/facet-config-#{unique_suffix}.yml") do
          message = /FACET_CONFIG_FILE is set but the file does not exist: '\/no\/such\/facet-config-.*\.yml'/
          expect_raises(Exception, message) { Facet::Config.load }
        end
      end
    end

    describe "DomainsConfig" do
      it "defaults to all domains enabled when neither included nor excluded is set" do
        cfg = build_config(
          domains: Config::DomainsConfig.new,
        )
        cfg.domain_enabled?("hr").should be_true
        cfg.domain_enabled?("crm").should be_true
        cfg.domain_enabled?("core").should be_true
      end

      it "enables only included domains when included is non-empty" do
        cfg = build_config(
          domains: Config::DomainsConfig.new(included: ["hr", "crm"]),
        )
        cfg.domain_enabled?("hr").should be_true
        cfg.domain_enabled?("crm").should be_true
        cfg.domain_enabled?("analytics").should be_false
        cfg.domain_enabled?("core").should be_false
      end

      it "disables only excluded domains when excluded is non-empty" do
        cfg = build_config(
          domains: Config::DomainsConfig.new(excluded: ["analytics"]),
        )
        cfg.domain_enabled?("hr").should be_true
        cfg.domain_enabled?("crm").should be_true
        cfg.domain_enabled?("core").should be_true
        cfg.domain_enabled?("analytics").should be_false
      end

      it "raises when both included and excluded are non-empty" do
        expect_raises(Exception, /mutually exclusive/) do
          build_config(
            domains: Config::DomainsConfig.new(included: ["hr"], excluded: ["analytics"]),
          )
        end
      end

      it "does not raise when both are empty" do
        cfg = build_config(
          domains: Config::DomainsConfig.new(included: [] of String, excluded: [] of String),
        )
        cfg.domain_enabled?("hr").should be_true
      end

      it "enables all domains when domains section is absent in YAML" do
        Config.reset!
        cfg = Config.instance
        cfg.domain_enabled?("hr").should be_true
        cfg.domain_enabled?("core").should be_true
      end
    end

    describe "MFAConfig" do
      it "defaults enforcement to preferred" do
        cfg = Config.from_yaml_node(build_mfa_config_yaml(nil))
        cfg.iam.mfa.enforcement.should eq("preferred")
        cfg.iam.mfa.enforcement_always?.should be_false
      end

      it "accepts the always enforcement mode" do
        cfg = Config.from_yaml_node(build_mfa_config_yaml("always"))
        cfg.iam.mfa.enforcement.should eq("always")
        cfg.iam.mfa.enforcement_always?.should be_true
      end

      it "accepts an explicit preferred enforcement mode" do
        cfg = Config.from_yaml_node(build_mfa_config_yaml("preferred"))
        cfg.iam.mfa.enforcement.should eq("preferred")
      end

      it "raises on an invalid enforcement value (fail closed)" do
        expect_raises(ArgumentError, /enforcement/) do
          Config.from_yaml_node(build_mfa_config_yaml("sometimes"))
        end
      end
    end

    describe "IAMConfig.secure_cookies" do
      it "defaults to secure cookies when the key is absent" do
        cfg = Config.from_yaml_node(build_iam_config_yaml("iam: {}"))
        cfg.iam.secure_cookies.should be_true
      end

      it "honors an explicit secure_cookies: false" do
        # The docker e2e stacks set this key; a loader that collapsed `false`
        # into `true` made the YAML key a lie (see e2e-harness plan, D2).
        cfg = Config.from_yaml_node(build_iam_config_yaml("iam:\n  secure_cookies: false"))
        cfg.iam.secure_cookies.should be_false
      end

      it "honors an explicit secure_cookies: true" do
        cfg = Config.from_yaml_node(build_iam_config_yaml("iam:\n  secure_cookies: true"))
        cfg.iam.secure_cookies.should be_true
      end
    end

    describe "MFAConfig.totp.enabled" do
      it "defaults TOTP to enabled when the key is absent" do
        cfg = Config.from_yaml_node(build_iam_config_yaml("iam: {}"))
        cfg.iam.mfa.totp.enabled.should be_true
      end

      it "honors an explicit totp.enabled: false" do
        cfg = Config.from_yaml_node(
          build_iam_config_yaml("iam:\n  mfa:\n    totp:\n      enabled: false")
        )
        cfg.iam.mfa.totp.enabled.should be_false
      end

      it "honors an explicit totp.enabled: true" do
        cfg = Config.from_yaml_node(
          build_iam_config_yaml("iam:\n  mfa:\n    totp:\n      enabled: true")
        )
        cfg.iam.mfa.totp.enabled.should be_true
      end
    end

    describe "AuthConfig" do
      it "defaults the auth mode to hybrid when the section is absent" do
        cfg = Config.from_yaml_node(build_iam_config_yaml("iam: {}"))
        cfg.iam.auth.mode.should eq("hybrid")
      end

      it "accepts the oidc_only mode" do
        cfg = Config.from_yaml_node(build_iam_config_yaml("iam:\n  auth:\n    mode: oidc_only"))
        cfg.iam.auth.mode.should eq("oidc_only")
      end

      it "raises on an invalid auth mode (fail closed, like enforcement)" do
        expect_raises(ArgumentError, /mode/) do
          Config.from_yaml_node(build_iam_config_yaml("iam:\n  auth:\n    mode: passwords_only"))
        end
      end
    end

    describe "LocalizationConfig" do
      it "defaults to auto and en" do
        cfg = Config.from_yaml_node(build_yaml_config(""))
        cfg.localization.default_timezone.should eq("auto")
        cfg.localization.default_language.should eq("en")
      end

      it "accepts explicit values" do
        cfg = Config.from_yaml_node(build_yaml_config("localization:\n  default_timezone: Europe/Paris\n  default_language: en"))
        cfg.localization.default_timezone.should eq("Europe/Paris")
        cfg.localization.default_language.should eq("en")
      end

      it "accepts the auto sentinel" do
        cfg = Config.from_yaml_node(build_yaml_config("localization:\n  default_timezone: auto\n  default_language: en"))
        cfg.localization.default_timezone.should eq("auto")
      end

      it "raises on a timezone the runtime cannot load" do
        expect_raises(ArgumentError, /IANA timezone/) do
          Config.from_yaml_node(build_yaml_config("localization:\n  default_timezone: Bogus/Nowhere"))
        end
      end

      it "raises on a language outside the allowlist" do
        expect_raises(ArgumentError, /default_language/) do
          Config.from_yaml_node(build_yaml_config("localization:\n  default_language: xx"))
        end
      end
    end

    describe "#scheme_base_url" do
      it "returns a scheme-bearing host verbatim (https)" do
        # The dev Caddy form: `https://localhost:3443`. The pre-fix
        # `IAM::Routes` code would have produced `https://https://localhost:3443`
        # from this value; `scheme_base_url` must preserve it unchanged.
        cfg = build_config(
          host: "https://localhost:3443",
        )
        cfg.scheme_base_url.should eq("https://localhost:3443")
      end

      it "returns a scheme-bearing host verbatim (http)" do
        cfg = build_config(
          host: "http://localhost:3000",
        )
        cfg.scheme_base_url.should eq("http://localhost:3000")
      end

      it "prepends https to a scheme-less host" do
        # The test-config form: `localhost:3000` — the accessor prepends the
        # scheme.
        cfg = build_config(
          host: "localhost:3000",
        )
        cfg.scheme_base_url.should eq("https://localhost:3000")
      end

      it "prepends https to a host with no port" do
        cfg = build_config(
          host: "app.example.com",
        )
        cfg.scheme_base_url.should eq("https://app.example.com")
      end
    end

    describe "DatabaseConfig" do
      it "defaults to no timeout when the database section is absent" do
        cfg = Config.from_yaml_node(build_database_config_yaml)
        cfg.database.statement_timeout_ms.should be_nil
      end

      it "loads statement_timeout_ms from the database section" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          database:
            statement_timeout_ms: 5000
          YAML
        ))
        cfg.database.statement_timeout_ms.should eq(5000)
      end

      it "treats an explicit null statement_timeout_ms as absent" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          database:
            statement_timeout_ms: null
          YAML
        ))
        cfg.database.statement_timeout_ms.should be_nil
      end

      it "rejects a negative statement_timeout_ms" do
        expect_raises(ArgumentError, /statement_timeout_ms/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              statement_timeout_ms: -100
            YAML
          ))
        end
      end

      describe "replica tuning" do
        it "defaults the replica knobs" do
          cfg = Config.from_yaml_node(build_database_config_yaml)
          cfg.database.replica_poll_interval_ms.should eq(5)
          cfg.database.replica_max_wait_ms.should eq(100)
          cfg.database.replica_stale_after_ms.should eq(2000)
          cfg.database.replica_trip_lag_bytes.should eq(30_720_000_i64)
          cfg.database.replica_recover_lag_bytes.should eq(10_240_000_i64)
          cfg.database.replica_trip_lag_sustained_ms.should eq(1000)
        end

        it "loads the breaker lag ceilings in bytes and the sustain window" do
          cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              replica_trip_lag_bytes: 1000
              replica_recover_lag_bytes: 500
              replica_trip_lag_sustained_ms: 250
            YAML
          ))
          cfg.database.replica_trip_lag_bytes.should eq(1000_i64)
          cfg.database.replica_recover_lag_bytes.should eq(500_i64)
          cfg.database.replica_trip_lag_sustained_ms.should eq(250)
        end

        it "accepts the deprecated _lag_ms aliases at 1024 bytes per millisecond" do
          cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              replica_trip_lag_ms: 30000
              replica_recover_lag_ms: 10000
            YAML
          ))
          cfg.database.replica_trip_lag_bytes.should eq(30_720_000_i64)
          cfg.database.replica_recover_lag_bytes.should eq(10_240_000_i64)
        end

        it "rejects setting both the bytes key and its _lag_ms alias" do
          expect_raises(ArgumentError, /cannot both be set/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                replica_trip_lag_bytes: 1000
                replica_trip_lag_ms: 1
              YAML
            ))
          end
        end

        it "loads the replica knobs from the database section" do
          cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              replica_poll_interval_ms: 10
              replica_max_wait_ms: 250
              replica_stale_after_ms: 5000
            YAML
          ))
          cfg.database.replica_poll_interval_ms.should eq(10)
          cfg.database.replica_max_wait_ms.should eq(250)
          cfg.database.replica_stale_after_ms.should eq(5000)
        end

        it "rejects a non-positive replica knob" do
          expect_raises(ArgumentError, /replica_max_wait_ms/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                replica_max_wait_ms: 0
              YAML
            ))
          end
        end

        it "rejects a non-positive lag ceiling or sustain window" do
          expect_raises(ArgumentError, /replica_trip_lag_bytes/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                replica_trip_lag_bytes: 0
              YAML
            ))
          end
          expect_raises(ArgumentError, /replica_trip_lag_sustained_ms/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                replica_trip_lag_sustained_ms: 0
              YAML
            ))
          end
        end
      end

      describe "cluster" do
        it "defaults to nil (back-compat single pool) when the section is absent" do
          cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              statement_timeout_ms: 5000
            YAML
          ))
          cfg.database.cluster.should be_nil
        end

        it "parses the grammar with sizing and a replica" do
          cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              cluster:
                databases:
                  main:
                    url: "postgres://db1:5432/facet"
                    initial_pool_size: 2
                    max_pool_size: 20
                    checkout_timeout_s: 5.0
                    replica:
                      url: "postgres://replica:5432/facet"
                      max_pool_size: 30
                    resources: ["*", "core", "iam", "$artifacts"]
                  hr_crm:
                    url: "postgres://db2:5432/facet"
                    resources: [hr, crm]
                  bulk_pool:
                    url: "postgres://db2:5432/facet"
                    max_pool_size: 8
                    resources: ["$bulk"]
            YAML
          ))
          cluster = cfg.database.cluster.not_nil!
          cluster.databases.size.should eq(3)

          main = cluster.databases[0]
          main.name.should eq("main")
          main.url.should eq("postgres://db1:5432/facet")
          main.resources.should eq(["*", "core", "iam", "$artifacts"])
          main.initial_pool_size.should eq(2)
          main.max_pool_size.should eq(20)
          main.checkout_timeout_s.should eq(5.0)
          replica = main.replica.not_nil!
          replica.url.should eq("postgres://replica:5432/facet")
          replica.max_pool_size.should eq(30)

          hr_crm = cluster.databases[1]
          hr_crm.resources.should eq(["hr", "crm"])
          hr_crm.replica.should be_nil

          bulk = cluster.databases[2]
          bulk.max_pool_size.should eq(8)
          bulk.resources.should eq(["$bulk"])
        end

        it "accepts a bare integer for checkout_timeout_s" do
          cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
            database:
              cluster:
                databases:
                  main:
                    url: "postgres://db1:5432/facet"
                    checkout_timeout_s: 2
                    resources: ["*"]
            YAML
          ))
          cfg.database.cluster.not_nil!.databases[0].checkout_timeout_s.should eq(2.0)
        end

        it "rejects a cluster with no '*' entry" do
          expect_raises(ArgumentError, /'\*'/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      url: "postgres://db1:5432/facet"
                      resources: [core]
              YAML
            ))
          end
        end

        it "rejects a cluster with several '*' entries" do
          expect_raises(ArgumentError, /'\*'/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      url: "postgres://db1:5432/facet"
                      resources: ["*"]
                    other:
                      url: "postgres://db2:5432/facet"
                      resources: ["*"]
              YAML
            ))
          end
        end

        it "rejects a resource claimed by two entries" do
          expect_raises(ArgumentError, /resource 'hr' appears in both/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      url: "postgres://db1:5432/facet"
                      resources: ["*", hr]
                    other:
                      url: "postgres://db2:5432/facet"
                      resources: [hr]
              YAML
            ))
          end
        end

        it "rejects an entry without a url" do
          expect_raises(ArgumentError, /url is required/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      resources: ["*"]
              YAML
            ))
          end
        end

        it "rejects an entry without resources" do
          expect_raises(ArgumentError, /resources/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      url: "postgres://db1:5432/facet"
              YAML
            ))
          end
        end

        it "rejects a replica without a url" do
          expect_raises(ArgumentError, /replica.url is required/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      url: "postgres://db1:5432/facet"
                      resources: ["*"]
                      replica:
                        max_pool_size: 4
              YAML
            ))
          end
        end

        it "rejects an empty resource string" do
          expect_raises(ArgumentError, /non-empty strings/) do
            Config.from_yaml_node(build_database_config_yaml(<<-YAML
              database:
                cluster:
                  databases:
                    main:
                      url: "postgres://db1:5432/facet"
                      resources: [""]
              YAML
            ))
          end
        end
      end
    end

    describe "CacheConfig" do
      it "defaults to a 300 s bound when the cache section is absent" do
        cfg = Config.from_yaml_node(build_database_config_yaml)
        cfg.cache.staleness_ttl_s.should eq(300)
      end

      it "loads staleness_ttl_s from the cache section" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          cache:
            staleness_ttl_s: 60
          YAML
        ))
        cfg.cache.staleness_ttl_s.should eq(60)
      end

      it "honors an explicit 0 as disabled" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          cache:
            staleness_ttl_s: 0
          YAML
        ))
        cfg.cache.staleness_ttl_s.should eq(0)
      end

      it "rejects a negative staleness_ttl_s (fail loud, not silently disabled)" do
        expect_raises(ArgumentError, /staleness_ttl_s/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            cache:
              staleness_ttl_s: -30
            YAML
          ))
        end
      end
    end

    describe "LogsConfig" do
      it "defaults when the logs section is absent" do
        cfg = Config.from_yaml_node(build_database_config_yaml)
        cfg.logs.format.should eq("json")
        cfg.logs.level.should eq("info")
        cfg.logs.stream.should eq("stdout")
      end

      it "loads format, level and stream from the logs section" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          logs:
            format: json
            level: warn
            stream: stderr
          YAML
        ))
        cfg.logs.format.should eq("json")
        cfg.logs.level.should eq("warn")
        cfg.logs.stream.should eq("stderr")
      end

      it "rejects an unknown format" do
        expect_raises(ArgumentError, /logs.format/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            logs:
              format: xml
            YAML
          ))
        end
      end

      it "rejects an unknown level" do
        expect_raises(ArgumentError, /logs.level/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            logs:
              level: loudest
            YAML
          ))
        end
      end

      it "rejects an unknown stream" do
        expect_raises(ArgumentError, /logs.stream/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            logs:
              stream: syslog
            YAML
          ))
        end
      end
    end

    describe "trusted_proxies" do
      it "defaults to an empty list when the key is absent" do
        cfg = Config.from_yaml_node(build_database_config_yaml)
        cfg.trusted_proxies.should eq([] of String)
      end

      it "loads the proxy list" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          trusted_proxies:
            - "127.0.0.1"
            - "::1"
          YAML
        ))
        cfg.trusted_proxies.should eq(["127.0.0.1", "::1"])
      end

      it "rejects an entry that trims to nothing (fail loud)" do
        expect_raises(ArgumentError, /trusted_proxies/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            trusted_proxies:
              - "127.0.0.1"
              - "   "
            YAML
          ))
        end
      end
    end

    describe "MutationsConfig" do
      it "defaults when the mutations section is absent" do
        cfg = Config.from_yaml_node(build_database_config_yaml)
        cfg.mutations.retention_days.should eq(180)
        cfg.mutations.retention_overrides.should be_empty
        cfg.mutations.compaction_cron.should eq("45 3 * * *")
        cfg.mutations.coalesce_window_minutes.should eq(3)
      end

      it "loads the mutations section" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          mutations:
            retention_days: 365
            retention_overrides:
              hr.Employee: 730
            compaction_cron: "30 2 * * *"
            coalesce_window_minutes: 10
          YAML
        ))
        cfg.mutations.retention_days.should eq(365)
        cfg.mutations.retention_overrides.should eq({"hr.Employee" => 730})
        cfg.mutations.compaction_cron.should eq("30 2 * * *")
        cfg.mutations.coalesce_window_minutes.should eq(10)
      end

      it "accepts coalesce_window_minutes = 0 (disables coalescing)" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          mutations:
            coalesce_window_minutes: 0
          YAML
        ))
        cfg.mutations.coalesce_window_minutes.should eq(0)
      end

      it "resolves the retention window per doctype (override wins, absent key falls back)" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          mutations:
            retention_days: 180
            retention_overrides:
              hr.Employee: 365
          YAML
        ))
        cfg.retention_days_for("hr", "Employee").should eq(365)
        cfg.retention_days_for("crm", "Company").should eq(180)
      end

      it "accepts retention_days = 0 (keep forever — compaction off)" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          mutations:
            retention_days: 0
          YAML
        ))
        cfg.mutations.retention_days.should eq(0)
      end

      it "rejects a negative retention_days" do
        expect_raises(ArgumentError, /retention_days/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            mutations:
              retention_days: -1
            YAML
          ))
        end
      end

      it "rejects a negative coalesce_window_minutes" do
        expect_raises(ArgumentError, /coalesce_window_minutes/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            mutations:
              coalesce_window_minutes: -1
            YAML
          ))
        end
      end

      it "rejects a non-positive retention override" do
        expect_raises(ArgumentError, /retention_overrides/) do
          Config.from_yaml_node(build_database_config_yaml(<<-YAML
            mutations:
              retention_overrides:
                hr.Employee: 0
            YAML
          ))
        end
      end
    end

    describe "MailConfig" do
      it "defaults the adapter to dev and the override to false when the mail section is absent" do
        cfg = Config.from_yaml_node(build_mail_config_yaml)
        cfg.mail.adapter.should eq("dev")
        cfg.mail.allow_dev_adapter_in_production.should be_false
      end

      it "parses the allow_dev_adapter_in_production override" do
        cfg = Config.from_yaml_node(build_mail_config_yaml(<<-YAML
          mail:
            adapter: dev
            allow_dev_adapter_in_production: true
          YAML
        ))
        cfg.mail.adapter.should eq("dev")
        cfg.mail.allow_dev_adapter_in_production.should be_true
      end
    end

    describe "mail dev-adapter gate" do
      it "raises when production boots with the default dev adapter (mail section absent)" do
        with_production_env do
          expect_raises(Exception, /allow_dev_adapter_in_production/) do
            Config.from_yaml_node(build_mail_config_yaml)
          end
        end
      end

      it "raises when production boots with an explicit dev adapter" do
        with_production_env do
          expect_raises(Exception, /not allowed in APP_ENV=production/) do
            Config.from_yaml_node(build_mail_config_yaml(<<-YAML
              mail:
                adapter: dev
              YAML
            ))
          end
        end
      end

      it "boots when allow_dev_adapter_in_production is set (air-gapped override)" do
        with_production_env do
          cfg = Config.from_yaml_node(build_mail_config_yaml(<<-YAML
            mail:
              adapter: dev
              allow_dev_adapter_in_production: true
            YAML
          ))
          cfg.mail.adapter.should eq("dev")
        end
      end

      it "boots with the smtp adapter" do
        with_production_env do
          cfg = Config.from_yaml_node(build_mail_config_yaml(<<-YAML
            mail:
              adapter: smtp
              smtp:
                host: smtp.example.test
                port: 587
            YAML
          ))
          cfg.mail.adapter.should eq("smtp")
        end
      end

      it "does not emit the dev-adapter warning during the config parse" do
        Config.reset_dev_adapter_warning!
        Log.capture("facet.config") do |logs|
          Config.from_yaml_node(build_mail_config_yaml)
          Config.from_yaml_node(build_mail_config_yaml)
          logs.empty
        end
      end

      it "emits the dev-adapter warning once per process from the boot call" do
        Config.reset_dev_adapter_warning!
        Log.capture("facet.config") do |logs|
          Config.warn_dev_mail_adapter_once
          logs.check(:warn, /Mail adapter is 'dev'/)
          Config.warn_dev_mail_adapter_once
          logs.empty
        end
      end
    end

    describe "production container config" do
      it "loads the production example with a 512 MiB heap cap" do
        env = {
          "FACET_HOST"                  => "localhost:3000",
          "FACET_BASE_URL"              => "http://localhost:3000",
          "FACET_ARTIFACT_BASE_URL"     => "http://localhost:3001",
          "FACET_ARTIFACT_GRANT_SECRET" => "test-grant-secret",
          "FACET_REDIS_URL"             => "redis://localhost:6379/1",
          "FACET_MAIL_FROM_ADDRESS"     => "facet@example.test",
          "FACET_MAIL_FROM_NAME"        => "Facet",
          "FACET_SMTP_HOST"             => "smtp.example.test",
          "FACET_SMTP_USERNAME"         => "test",
          "FACET_SMTP_PASSWORD"         => "test",
          "FACET_SECRETS_MASTER_KEY"    => TEST_MASTER_KEY,
          "FACET_AI_API_ENDPOINT"       => nil,
          "FACET_AI_API_KEY"            => nil,
          "FACET_AI_MODEL"              => nil,
        } of String => String?
        previous = env.keys.map { |key| {key, ENV[key]?} }

        begin
          env.each do |key, value|
            if value
              ENV[key] = value
            else
              ENV.delete(key)
            end
          end

          with_production_env do
            path = File.expand_path("../docker/config.production.example.yml", __DIR__)
            Config.load(path).memory.max_heap_mb.should eq(512)
          end
        ensure
          previous.each do |key, value|
            if value
              ENV[key] = value
            else
              ENV.delete(key)
            end
          end
        end
      end

      it "renders the default config and exports its heap cap" do
        with_backend_entrypoint_sandbox do |root|
          result = run_backend_entrypoint(root)
          default_path = File.join(root, "app", "config.production.yml")

          result[:exit_code].should eq(0)
          result[:cap].should eq("536870912")
          File.exists?(default_path).should be_true
          result[:output].should contain("backend: resolved config file #{default_path}")
          result[:output].should contain("512 MiB from memory.max_heap_mb")
        end
      end

      it "keeps an existing default config and exports its heap cap" do
        with_backend_entrypoint_sandbox do |root|
          default_path = File.join(root, "app", "config.production.yml")
          File.write(default_path, "# keep-default\nmemory:\n  max_heap_mb: 64\n")

          result = run_backend_entrypoint(root)

          result[:exit_code].should eq(0)
          result[:cap].should eq("67108864")
          File.read(default_path).should contain("# keep-default")
          result[:output].should contain("exists — skipping the config render")
        end
      end

      it "prefers an explicit config file without logging its secrets" do
        with_backend_entrypoint_sandbox do |root|
          default_path = File.join(root, "app", "config.production.yml")
          explicit_path = File.join(root, "explicit.yml")
          secret = "entrypoint-secret-marker"
          File.write(default_path, "# keep-default\nmemory:\n  max_heap_mb: 64\n")
          File.write(explicit_path, "password: #{secret}\nmemory:\n  max_heap_mb: 128\n")

          result = run_backend_entrypoint(root, explicit_path)

          result[:exit_code].should eq(0)
          result[:cap].should eq("134217728")
          result[:config_file].should eq(explicit_path)
          File.read(default_path).should contain("# keep-default")
          result[:output].should contain("backend: resolved config file #{explicit_path}")
          result[:output].should contain("128 MiB from memory.max_heap_mb")
          result[:output].should_not contain(secret)
        end
      end

      it "skips the default render for an explicit config file" do
        with_backend_entrypoint_sandbox do |root|
          default_path = File.join(root, "app", "config.production.yml")
          explicit_path = File.join(root, "explicit.yml")
          File.write(explicit_path, "memory:\n  max_heap_mb: 128\n")

          result = run_backend_entrypoint(root, explicit_path)

          result[:exit_code].should eq(0)
          result[:cap].should eq("134217728")
          File.exists?(default_path).should be_false
          result[:output].should contain("FACET_CONFIG_FILE is set — skipping the config render")
        end
      end

      it "keeps an explicit environment heap cap above both config files" do
        with_backend_entrypoint_sandbox do |root|
          default_path = File.join(root, "app", "config.production.yml")
          explicit_path = File.join(root, "explicit.yml")
          File.write(default_path, "memory:\n  max_heap_mb: 64\n")
          File.write(explicit_path, "memory:\n  max_heap_mb: 128\n")

          result = run_backend_entrypoint(root, explicit_path, "123456789")

          result[:exit_code].should eq(0)
          result[:cap].should eq("123456789")
          result[:output].should contain("effective heap cap 123456789 bytes (explicit GC_MAXIMUM_HEAP_SIZE override)")
          result[:output].should_not contain("128 MiB from memory.max_heap_mb")
        end
      end

      it "fails boot for a missing explicit config file" do
        with_backend_entrypoint_sandbox do |root|
          default_path = File.join(root, "app", "config.production.yml")
          missing_path = File.join(root, "missing.yml")

          result = run_backend_entrypoint(root, missing_path)

          result[:exit_code].should eq(1)
          result[:cap].should be_nil
          File.exists?(default_path).should be_false
          result[:output].should contain("FACET_CONFIG_FILE is set but the file does not exist: #{missing_path}")
        end
      end
    end

    # An empty YAML section parses to a node that wraps nil; a key read on
    # such a node raises a raw YAML error. Every section loader must treat a
    # present-but-empty section like an absent one, so a fully commented-out
    # section body never crashes the config load.
    describe "empty optional sections" do
      it "treats an empty jobs: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("jobs:"))
        cfg.jobs.retention_days.should eq(30)
        cfg.jobs.enabled.should be_true
      end

      it "treats an empty webhook: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("webhook:"))
        cfg.webhook.timeout_s.should eq(10)
        cfg.webhook.reconcile_window_hours.should eq(24)
      end

      it "treats an empty dev: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("dev:"))
        cfg.dev.domain_watch.should be_nil
      end

      it "treats an empty import_export: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("import_export:"))
        cfg.import_export.wait_poll_ms.should eq(500)
        cfg.import_export.wait_timeout_s.should eq(30)
      end

      it "treats an empty memory: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("memory:"))
        cfg.memory.max_heap_mb.should eq(0)
      end

      it "reads memory.max_heap_mb and rejects a negative value" do
        cfg = Config.from_yaml_node(build_yaml_config("memory:\n  max_heap_mb: 512"))
        cfg.memory.max_heap_mb.should eq(512)

        expect_raises(ArgumentError) do
          Config.from_yaml_node(build_yaml_config("memory:\n  max_heap_mb: -1"))
        end
      end

      it "treats an empty mutations: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("mutations:"))
        cfg.mutations.retention_days.should eq(180)
        cfg.mutations.coalesce_window_minutes.should eq(3)
      end

      it "treats an empty iam: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("iam:"))
        cfg.iam.secure_cookies.should be_true
        cfg.iam.auth.mode.should eq("hybrid")
      end

      it "treats an empty mail: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("mail:"))
        cfg.mail.adapter.should eq("dev")
      end

      it "treats an empty lua: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("lua:"))
        cfg.lua.instruction_limit.should eq(1_000_000)
        cfg.lua.memory_limit_mb.should eq(32)
        cfg.lua.time_limit_s.should eq(0.5)
      end

      it "treats an empty hooks: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("hooks:"))
        cfg.hooks.lease_ttl_s.should eq(600)
      end

      it "treats an empty mcp: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("mcp:"))
        cfg.mcp.max_concurrency_per_sid.should eq(4)
      end

      it "treats an empty sidecar: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("sidecar:"))
        cfg.sidecar.reconcile_cron.should eq("0 */1 * * *")
      end

      it "treats an empty tombstone: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("tombstone:"))
        cfg.tombstone.content_retention_days.should eq(30)
      end

      it "treats an empty cache: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("cache:"))
        cfg.cache.staleness_ttl_s.should eq(300)
      end

      it "treats an empty websocket: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("websocket:"))
        cfg.websocket.collection.max_subscribers_per_doctype.should eq(32)
      end

      it "treats an empty logs: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("logs:"))
        cfg.logs.format.should eq("json")
        cfg.logs.level.should eq("info")
        cfg.logs.stream.should eq("stdout")
      end

      it "treats an empty localization: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("localization:"))
        cfg.localization.default_timezone.should eq("auto")
        cfg.localization.default_language.should eq("en")
      end

      it "treats an empty domains: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("domains:"))
        cfg.domain_enabled?("hr").should be_true
      end

      it "treats an empty database: section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("database:"))
        cfg.database.statement_timeout_ms.should be_nil
        cfg.database.cluster.should be_nil
      end
    end

    describe "assistant null keys" do
      # The `!env?` collapse (Util::YamlInclude) rewrites an unset variable
      # to an explicit YAML null — the key is present, the value nil. The
      # shipped production example renders `api_endpoint` / `model` exactly
      # this way when the FACET_AI_* variables are unset, so a null must
      # fall back to the default, not fail the boot with a nil cast.
      it "falls back to defaults when api_endpoint and model are explicit nulls" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          assistant:
            api_endpoint:
            api_key:
            model:
          YAML
        ))
        cfg.assistant.api_endpoint.should eq("https://api.openai.com/v1")
        cfg.assistant.model.should eq("gpt-4o")
        cfg.assistant.api_key.should be_nil
      end

      it "keeps values that are present" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          assistant:
            api_endpoint: "https://llm.example.tld/v1"
            model: "claude-sonnet"
          YAML
        ))
        cfg.assistant.api_endpoint.should eq("https://llm.example.tld/v1")
        cfg.assistant.model.should eq("claude-sonnet")
      end
    end

    describe "assistant include_usage" do
      # The provider request asks for `stream_options.include_usage` by
      # default; an operator turns it off for a provider that rejects the
      # field. `!= false` keeps the explicit `false` settable — a plain
      # `|| true` collapse would read it back as `true`.
      it "defaults to true when the key is absent" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          assistant:
            model: "gpt-4o"
          YAML
        ))
        cfg.assistant.include_usage?.should be_true
      end

      it "keeps an explicit false" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          assistant:
            include_usage: false
          YAML
        ))
        cfg.assistant.include_usage?.should be_false
      end

      it "keeps an explicit true" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          assistant:
            include_usage: true
          YAML
        ))
        cfg.assistant.include_usage?.should be_true
      end

      it "keeps an explicit false" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          assistant:
            include_usage: false
          YAML
        ))
        cfg.assistant.include_usage?.should be_false
      end
    end

    describe "empty sub-sections" do
      it "treats empty iam sub-sections like absent ones" do
        cfg = Config.from_yaml_node(build_yaml_config("iam:\n  jwt:\n  mfa:\n  auth:"))
        cfg.iam.jwt.access_token_ttl.should eq(900)
        cfg.iam.mfa.enforcement.should eq("preferred")
        cfg.iam.auth.mode.should eq("hybrid")
      end

      it "treats an empty iam.mfa.totp sub-section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("iam:\n  mfa:\n    totp:"))
        cfg.iam.mfa.totp.enabled.should be_true
      end

      it "treats an empty mail.smtp sub-section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("mail:\n  smtp:"))
        cfg.mail.smtp.host.should eq("localhost")
        cfg.mail.smtp.port.should eq(587)
      end

      it "treats an empty dev.domain_watch sub-section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("dev:\n  domain_watch:"))
        cfg.dev.domain_watch.should be_nil
      end

      it "treats an empty event.stream sub-section like an absent one" do
        cfg = Config.from_yaml_node(YAML.parse(
          <<-YAML
            event:
              url: "redis://localhost:6379/1"
              stream:
            artifact_base_url: "http://localhost:3001"
            artifact_grant_secret: "test-grant-secret"
            artifact:
              storage:
                type: filesystem
                directory: tmp/uploads/test/store
            secrets:
              master_key: "#{TEST_MASTER_KEY}"
          YAML
        ))
        cfg.event.stream.max_block_time.should eq(2.0)
        cfg.event.stream.min_block_time.should eq(0.1)
      end

      it "treats an empty websocket.collection sub-section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("websocket:\n  collection:"))
        cfg.websocket.collection.max_subscribers_per_doctype.should eq(32)
      end

      it "treats an empty database.cluster sub-section like an absent one" do
        cfg = Config.from_yaml_node(build_yaml_config("database:\n  cluster:"))
        cfg.database.cluster.should be_nil
      end

      it "treats an empty cluster replica entry like an absent one" do
        cfg = Config.from_yaml_node(build_database_config_yaml(<<-YAML
          database:
            cluster:
              databases:
                main:
                  url: "postgres://localhost:5432/facet"
                  resources: ["*"]
                  replica:
          YAML
        ))
        cluster = cfg.database.cluster.not_nil!
        cluster.databases.size.should eq(1)
        cluster.databases.first.replica.should be_nil
      end
    end

    describe "empty required sections" do
      it "raises the missing-event message, not a raw YAML error, when the event section is empty" do
        expect_raises(Exception, /Missing 'event' key/) do
          Config.from_yaml_node(YAML.parse(
            <<-YAML
              event:
              artifact_base_url: "http://localhost:3001"
              artifact_grant_secret: "test-grant-secret"
              artifact:
                storage:
                  type: filesystem
                  directory: tmp/uploads/test/store
              secrets:
                master_key: "#{TEST_MASTER_KEY}"
            YAML
          ))
        end
      end

      it "raises the missing-storage message, not a raw YAML error, when the artifact section is empty" do
        expect_raises(Exception, /Missing required config key 'artifact\.storage'/) do
          Config.from_yaml_node(YAML.parse(
            <<-YAML
              event:
                url: "redis://localhost:6379/1"
              artifact_base_url: "http://localhost:3001"
              artifact_grant_secret: "test-grant-secret"
              artifact:
              secrets:
                master_key: "#{TEST_MASTER_KEY}"
            YAML
          ))
        end
      end
    end

    describe "memory-review config wiring" do
      it "loads the reported defaults" do
        cfg = Config.from_yaml_node(build_yaml_config(""))

        cfg.iam_redis_index_reconcile_cron.should eq("0 * * * *")
        cfg.portable_archive.max_expanded_bytes.should eq(1_073_741_824_i64)
        cfg.portable_archive.max_entries.should eq(100_000)
        cfg.portable_archive.max_metadata_bytes.should eq(16_777_216_i64)
        cfg.portable_archive.max_document_entry_bytes.should eq(8_388_608_i64)
        cfg.portable_export.batch_rows.should eq(1_000)
        cfg.portable_export.batch_bytes.should eq(8_388_608_i64)
        cfg.portable_export.max_row_bytes.should eq(8_388_608_i64)
        cfg.portable_bulk.chunk_rows.should eq(5_000)
        cfg.portable_bulk.chunk_bytes.should eq(16_777_216_i64)
        cfg.portable_bulk.max_row_bytes.should eq(8_388_608_i64)
        cfg.portable_bulk.cli_max_chunk_rows.should eq(50_000)
        cfg.portable_bulk.cli_max_chunk_bytes.should eq(67_108_864_i64)
        cfg.import_export.export_batch_rows.should eq(500)
        cfg.import_export.export_batch_bytes.should eq(8_388_608_i64)
        cfg.import_export.export_max_row_bytes.should eq(8_388_608_i64)
        cfg.cache.definition_hit_capacity.should eq(1_024)
        cfg.cache.definition_miss_capacity.should eq(256)
        cfg.cache.role_hit_capacity.should eq(256)
        cfg.cache.role_miss_capacity.should eq(64)
        cfg.cache.oidc_discovery_capacity.should eq(128)
        cfg.cache.oidc_discovery_ttl_s.should eq(300)
        cfg.cache.template_compile_capacity.should eq(512)
        cfg.cache.template_compile_source_bytes.should eq(1_048_576_i64)
        cfg.cache.expiry_sweep_cron.should eq("* * * * *")
        cfg.metrics.active_accounts_trim_cron.should eq("*/5 * * * *")
      end

      it "loads overrides from the reported YAML keys" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          iam:
            redis_index_reconcile_cron: "15 * * * *"
          portable_archive:
            max_expanded_bytes: 1001
            max_entries: 1002
            max_metadata_bytes: 1003
            max_document_entry_bytes: 1004
          portable_export:
            batch_rows: 1005
            batch_bytes: 1006
            max_row_bytes: 1007
          portable_bulk:
            chunk_rows: 1008
            chunk_bytes: 1009
            max_row_bytes: 1010
            cli_max_chunk_rows: 1011
            cli_max_chunk_bytes: 1012
          import_export:
            export_batch_rows: 1013
            export_batch_bytes: 1014
            export_max_row_bytes: 1015
          cache:
            definition_hit_capacity: 1016
            definition_miss_capacity: 1017
            role_hit_capacity: 1018
            role_miss_capacity: 1019
            oidc_discovery_capacity: 1020
            oidc_discovery_ttl_s: 1021
            template_compile_capacity: 1022
            template_compile_source_bytes: 1023
            expiry_sweep_cron: "*/2 * * * *"
          metrics:
            active_accounts_trim_cron: "*/7 * * * *"
          YAML
        ))

        cfg.iam_redis_index_reconcile_cron.should eq("15 * * * *")
        cfg.portable_archive.max_expanded_bytes.should eq(1_001_i64)
        cfg.portable_archive.max_entries.should eq(1_002)
        cfg.portable_archive.max_metadata_bytes.should eq(1_003_i64)
        cfg.portable_archive.max_document_entry_bytes.should eq(1_004_i64)
        cfg.portable_export.batch_rows.should eq(1_005)
        cfg.portable_export.batch_bytes.should eq(1_006_i64)
        cfg.portable_export.max_row_bytes.should eq(1_007_i64)
        cfg.portable_bulk.chunk_rows.should eq(1_008)
        cfg.portable_bulk.chunk_bytes.should eq(1_009_i64)
        cfg.portable_bulk.max_row_bytes.should eq(1_010_i64)
        cfg.portable_bulk.cli_max_chunk_rows.should eq(1_011)
        cfg.portable_bulk.cli_max_chunk_bytes.should eq(1_012_i64)
        cfg.import_export.export_batch_rows.should eq(1_013)
        cfg.import_export.export_batch_bytes.should eq(1_014_i64)
        cfg.import_export.export_max_row_bytes.should eq(1_015_i64)
        cfg.cache.definition_hit_capacity.should eq(1_016)
        cfg.cache.definition_miss_capacity.should eq(1_017)
        cfg.cache.role_hit_capacity.should eq(1_018)
        cfg.cache.role_miss_capacity.should eq(1_019)
        cfg.cache.oidc_discovery_capacity.should eq(1_020)
        cfg.cache.oidc_discovery_ttl_s.should eq(1_021)
        cfg.cache.template_compile_capacity.should eq(1_022)
        cfg.cache.template_compile_source_bytes.should eq(1_023_i64)
        cfg.cache.expiry_sweep_cron.should eq("*/2 * * * *")
        cfg.metrics.active_accounts_trim_cron.should eq("*/7 * * * *")
      end

      it "rejects zero capacities and byte budgets with the key name" do
        cases = [
          {"portable_archive:\n  max_expanded_bytes: 0", "portable_archive.max_expanded_bytes"},
          {"portable_archive:\n  max_entries: 0", "portable_archive.max_entries"},
          {"portable_export:\n  batch_rows: 0", "portable_export.batch_rows"},
          {"portable_export:\n  batch_bytes: 0", "portable_export.batch_bytes"},
          {"portable_bulk:\n  chunk_rows: 0", "portable_bulk.chunk_rows"},
          {"portable_bulk:\n  cli_max_chunk_bytes: 0", "portable_bulk.cli_max_chunk_bytes"},
          {"import_export:\n  export_batch_rows: 0", "import_export.export_batch_rows"},
          {"import_export:\n  export_max_row_bytes: 0", "import_export.export_max_row_bytes"},
          {"cache:\n  definition_hit_capacity: 0", "cache.definition_hit_capacity"},
          {"cache:\n  role_miss_capacity: 0", "cache.role_miss_capacity"},
          {"cache:\n  oidc_discovery_ttl_s: 0", "cache.oidc_discovery_ttl_s"},
          {"cache:\n  template_compile_source_bytes: 0", "cache.template_compile_source_bytes"},
        ]

        cases.each do |block, key|
          error = expect_raises(ArgumentError) do
            Config.from_yaml_node(build_yaml_config(block))
          end
          error.message.to_s.should contain(key)
        end
      end

      it "rejects invalid cron expressions with the key name" do
        cases = [
          {"iam:\n  redis_index_reconcile_cron: \"@reboot\"", "iam.redis_index_reconcile_cron"},
          {"cache:\n  expiry_sweep_cron: \"@reboot\"", "cache.expiry_sweep_cron"},
          {"metrics:\n  active_accounts_trim_cron: \"@reboot\"", "metrics.active_accounts_trim_cron"},
        ]

        cases.each do |block, key|
          error = expect_raises(ArgumentError) do
            Config.from_yaml_node(build_yaml_config(block))
          end
          error.message.to_s.should contain(key)
        end
      end

      it "treats empty new sections like absent sections" do
        cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
          portable_archive:
          portable_export:
          portable_bulk:
          metrics:
          YAML
        ))
        cfg.portable_archive.max_entries.should eq(100_000)
        cfg.portable_export.batch_rows.should eq(1_000)
        cfg.portable_bulk.chunk_rows.should eq(5_000)
        cfg.metrics.active_accounts_trim_cron.should eq("*/5 * * * *")
      end
    end
  end

  describe Secrets::Config do
    it "loads a full secrets section" do
      cfg = Secrets::Config.from_yaml(YAML.parse(
        <<-YAML
          master_key: "#{TEST_MASTER_KEY}"
          bcrypt_cost: 10
          staging_ttl_seconds: 600
          prune_after_days: 7
          prune_cron: "0 3 * * *"
        YAML
      ))
      cfg.bcrypt_cost.should eq(10)
      cfg.staging_ttl_seconds.should eq(600)
      cfg.prune_after_days.should eq(7)
      cfg.prune_cron.should eq("0 3 * * *")
      cfg.key_bytes.size.should eq(32)
    end

    it "applies defaults for absent keys" do
      cfg = Secrets::Config.from_yaml(YAML.parse(
        <<-YAML
          master_key: "#{TEST_MASTER_KEY}"
        YAML
      ))
      cfg.bcrypt_cost.should eq(12)
      cfg.staging_ttl_seconds.should eq(900)
      cfg.prune_after_days.should eq(30)
      cfg.prune_cron.should eq("45 4 * * *")
    end

    it "fails closed on an absent section" do
      expect_raises(ArgumentError, /master_key/) do
        Secrets::Config.from_yaml(nil).validate!
      end
    end

    it "raises on a missing master_key" do
      expect_raises(ArgumentError, /master_key/) do
        Secrets::Config.from_yaml(YAML.parse(
          <<-YAML
            bcrypt_cost: 10
          YAML
        )).validate!
      end
    end

    it "raises on a master_key that decodes to fewer than 32 bytes" do
      expect_raises(ArgumentError, /at least/) do
        Secrets::Config.from_yaml(YAML.parse(
          <<-YAML
            master_key: "c2hvcnQ="
          YAML
        )).validate!
      end
    end

    it "raises on a non-base64 master_key" do
      expect_raises(ArgumentError, /base64/) do
        Secrets::Config.from_yaml(YAML.parse(
          <<-YAML
            master_key: "not valid base64 !!!"
          YAML
        )).validate!
      end
    end

    it "fails the config-file load when the secrets section is absent" do
      expect_raises(ArgumentError, /secrets\.master_key/) do
        Config.from_yaml_node(YAML.parse(
          <<-YAML
            event:
              url: "redis://localhost:6379/1"
            artifact_base_url: "http://localhost:3001"
            artifact_grant_secret: "test-grant-secret"
            artifact:
              storage:
                type: filesystem
                directory: tmp/uploads/test/store
          YAML
        ))
      end
    end

    it "parses a section with only some keys (defaults keep the rest)" do
      cfg = Secrets::Config.from_yaml(YAML.parse(
        <<-YAML
          bcrypt_cost: 4
        YAML
      ))
      cfg.bcrypt_cost.should eq(4)
      cfg.staging_ttl_seconds.should eq(900)
      cfg.prune_cron.should eq("45 4 * * *")
    end

    it "treats an empty section like an absent one (fail closed)" do
      # A present-but-empty `secrets:` node wraps nil, so the parser must
      # short-circuit before any key read on that node.
      raw = YAML.parse("secrets:")
      expect_raises(ArgumentError, /secrets\.master_key/) do
        Secrets::Config.from_yaml(raw["secrets"]?).validate!
      end
    end

    it "loads through the config-file path when master_key is present" do
      cfg = Config.from_yaml_node(build_yaml_config(""))
      cfg.secrets.master_key.should eq(TEST_MASTER_KEY)
      cfg.secrets.bcrypt_cost.should eq(12)
    end

    it "fails the config-file load with the master_key message when the secrets section is empty" do
      expect_raises(ArgumentError, /secrets\.master_key/) do
        Config.from_yaml_node(YAML.parse(
          <<-YAML
            event:
              url: "redis://localhost:6379/1"
            artifact_base_url: "http://localhost:3001"
            artifact_grant_secret: "test-grant-secret"
            artifact:
              storage:
                type: filesystem
                directory: tmp/uploads/test/store
            secrets:
          YAML
        ))
      end
    end

    it "rejects an unknown key id" do
      cfg = Secrets::Config.new(master_key: TEST_MASTER_KEY)
      expect_raises(ArgumentError, /key id/) do
        cfg.key_bytes("rotated-2026")
      end
    end
  end

  describe "WriteLimiter::Config loading" do
    it "is disabled when the section is absent" do
      cfg = Config.from_yaml_node(build_yaml_config(""))
      cfg.write_limiter.disabled?.should be_true
    end

    it "parses the write_limiter section" do
      cfg = Config.from_yaml_node(build_yaml_config(<<-YAML
        write_limiter:
          rate: 10
          burst: 20
          max_concurrency: 4
          replicas: 2
        YAML
      ))
      cfg.write_limiter.effective_rate.should eq(5.0)
      cfg.write_limiter.effective_burst.should eq(20)
      cfg.write_limiter.max_concurrency.should eq(4)
      cfg.write_limiter.disabled?.should be_false
    end

    it "raises on a replica count below one" do
      expect_raises(Exception, /replicas/) do
        Config.from_yaml_node(build_yaml_config("write_limiter:\n  rate: 1\n  replicas: 0"))
      end
    end

    it "raises on a negative rate" do
      expect_raises(Exception, /rate/) do
        Config.from_yaml_node(build_yaml_config("write_limiter:\n  rate: -1"))
      end
    end
  end
end
