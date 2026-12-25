# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "yaml"
require "log"
require "./cron/parser"
require "./util/money"
require "./util/yaml_include"
require "./database/cluster_config"
require "./settings/keys"
require "./event/config"
require "./assistant/config"
require "./artifact/config"
require "./secrets/config"
require "./iam/config"
require "./emails/config"
require "./mutation/config"
require "./dev/config"
require "./webhook/config"
require "./jobs/config"
require "./package/config"
require "./write_limiter"
require "./app/address"

module Facet
  # Loads environment configuration from `config.#{APP_ENV}.yml`.
  #
  # The config file is the single source of truth for all runtime settings.
  # Environment variables override specific values at the edges (e.g. secrets)
  # but the structure is always driven by the YAML file.
  #
  # ## Golden rule
  #
  # Redis is a required dependency. The `event:` section must be present in
  # `config.{env}.yml` and contain a valid `url`. Without Redis, the system
  # cannot function — the event publisher will raise on flush.
  class Config
    # ── Schema ──────────────────────────────────────────────────────────

    getter snapshot_every : Int32
    getter iam : IAMConfig
    # Boot-only schedule read from `iam.redis_index_reconcile_cron`.
    # This stays on `Config` because `IAMConfig` is concern-owned.
    getter iam_redis_index_reconcile_cron : String
    getter event : Event::Config
    getter host : String
    getter base_url : String
    getter artifact_base_url : String
    getter artifact_grant_secret : String
    getter artifact_grant_secret_previous : String?
    getter artifact : Facet::Artifact::Config
    getter domains : DomainsConfig
    getter mail : MailConfig
    getter assistant : Facet::Assistant::Config
    getter lua : LuaConfig
    getter hooks : HooksConfig
    getter jobs : JobsConfig
    getter webhook : WebhookConfig
    getter mcp : MCPConfig
    getter sidecar : SidecarConfig
    getter tombstone : TombstoneConfig
    getter mutations : MutationsConfig
    getter cache : CacheConfig
    getter websocket : WebsocketConfig
    getter secrets : Facet::Secrets::Config
    getter import_export : ImportExportConfig
    getter portable_archive : PortableArchiveConfig
    getter portable_export : PortableExportConfig
    getter portable_bulk : PortableBulkConfig
    getter metrics : MetricsConfig
    getter memory : MemoryConfig
    getter dev : DevConfig
    getter database : DatabaseConfig
    getter logs : LogsConfig
    getter localization : LocalizationConfig
    getter write_limiter : Facet::WriteLimiter::Config
    getter notifications : NotificationsConfig
    getter packages : PackagesConfig
    getter app_hosting : Facet::App::Address::Config

    # Addresses of the reverse proxies that face this server (the optional
    # top-level `trusted_proxies:` list, default empty). The client-IP
    # resolver (`Util::ClientIp.resolve`) reads this list: a request whose
    # socket peer is on it may carry a trusted `X-Forwarded-For` chain,
    # and the resolver returns the first untrusted hop; every other
    # request keeps its socket host, and the header is ignored. An entry
    # can choose the client IP the server sees — keep the list exact.
    # Entries are bare hosts: no port, no brackets.
    getter trusted_proxies : Array(String)

    # ── Database Config ──────────────────────────────────────────────────

    # The optional `database:` section. `statement_timeout_ms` is applied as
    # the PostgreSQL session `statement_timeout` on every pooled connection
    # of the server process (see `Database.init`). `nil` — the section or
    # key absent — leaves the PG default (no timeout). CLI entry points
    # never pass it, so long-running migration DDL and reproject workers
    # cannot be cancelled.
    #
    # `cluster` holds the parsed `database.cluster:` section — the route
    # table grammar (see `Facet::Database::ClusterConfig`). `nil` — the
    # section absent — is the back-compat shape: one pool from DATABASE_URL,
    # no separate read-only pool, no read-only enforcement.
    #
    # The `replica_*` knobs tune the read-replica routing (see
    # `Facet::Database::ReplicaWatermark` and `doc/backend/read-replica.md`).
    # They apply only to entries whose `replica:` URL differs from the entry
    # URL — a same-URL `replica:` (the test tripwire) stays inert.
    # `replica_poll_interval_ms` — how often the watermark fiber polls the
    # replica for its replay position. `replica_max_wait_ms` — the longest a
    # read waits for the replica to catch up before falling back to the
    # primary. `replica_stale_after_ms` — how long without a successful poll
    # before the replica counts as unhealthy and every read goes to the
    # primary.
    #
    # The breaker knobs (see `doc/backend/read-replica.md` → Circuit breaker):
    # `replica_trip_poll_interval_ms` — the poll cadence while the breaker is
    # open. `replica_trip_after` — failed polls in a row that trip it.
    # `replica_recover_after` — healthy polls in a row that recover it.
    # `replica_trip_lag_bytes` — a lag ceiling: a poll above it starts or
    # continues a sustained-lag run. `replica_recover_lag_bytes` — a
    # recovering poll must measure at or under this.
    # `replica_trip_lag_sustained_ms` — milliseconds the lag must stay above
    # the trip ceiling before the breaker trips. The deprecated
    # `replica_trip_lag_ms` and `replica_recover_lag_ms` keys still load,
    # converted at 1024 bytes per millisecond.
    record DatabaseConfig,
      statement_timeout_ms : Int32? = nil,
      cluster : Database::ClusterConfig? = nil,
      replica_poll_interval_ms : Int32 = 5,
      replica_max_wait_ms : Int32 = 100,
      replica_stale_after_ms : Int32 = 2000,
      replica_trip_poll_interval_ms : Int32 = 10_000,
      replica_trip_after : Int32 = 2,
      replica_recover_after : Int32 = 3,
      replica_trip_lag_bytes : Int64 = 30_720_000_i64,
      replica_recover_lag_bytes : Int64 = 10_240_000_i64,
      replica_trip_lag_sustained_ms : Int32 = 1000

    # ── Logging Config ─────────────────────────────────────────────────

    # The optional `logs:` section. Drives the explicit log setup
    # (`Facet::Logging.setup`, called from `CLI.run`) — the app's own log
    # binding, replacing the env-driven one the shrine shard performs at
    # require time.
    #
    # - `format` — "json" (one JSON object per line, the default) or
    #   "text" (stdlib `Log::ShortFormat`, human-readable, for local
    #   development).
    # - `level` — the minimum severity bound to every source
    #   (trace … fatal). Parsed case-insensitively.
    # - `stream` — "stdout" (default) or "stderr". An operator routes
    #   error streams by level at the container level.
    #
    # Service identity is not a config key: `OTEL_SERVICE_NAME` and
    # `OTEL_RESOURCE_ATTRIBUTES` name the service and carry the
    # deployment attributes (see `doc/backend/logging.md`).
    #
    # Every key is validated at load — see `load_logs`.
    record LogsConfig,
      format : String = "json",
      level : String = "info",
      stream : String = "stdout"

    # ── Domain Config ──────────────────────────────────────────────────────

    # Controls which domains this server instance handles.
    #
    # - If `included` is non-empty, only those domains are active.
    # - If `excluded` is non-empty, all domains *except* those are active.
    # - If both are empty, all domains are active (default).
    # - `included` and `excluded` are **mutually exclusive** — if both are
    #   non-empty, a hard error is raised at config load time.
    #
    # When a domain is excluded, endpoints for that domain return 404
    # and WebSocket subscriptions to that domain are rejected.
    record DomainsConfig,
      included : Array(String) = [] of String,
      excluded : Array(String) = [] of String

    # Returns true if the given domain should be handled by this instance.
    def domain_enabled?(domain : String) : Bool
      if @domains.included.empty?
        # No inclusion list → all domains are enabled unless excluded
        !@domains.excluded.includes?(domain)
      else
        # Inclusion list is authoritative
        @domains.included.includes?(domain)
      end
    end

    # The public-facing base URL with a scheme, derived from `host`.
    #
    # `host` may carry a scheme (e.g. `https://localhost:3443` when a reverse
    # proxy terminates TLS in front of Kemal) or be scheme-less
    # (`localhost:3000`). This accessor normalizes both forms so callers never
    # have to inline the scheme check — use it whenever a fully-qualified
    # public URL is needed (outbound email links, signed-URL issuers, etc.).
    # When `host` is scheme-less the scheme defaults to `https`.
    def scheme_base_url : String
      return @host if @host.starts_with?("http://") || @host.starts_with?("https://")
      "https://#{@host}"
    end

    # ── Localization records ─────────────────────────────────────────
    #
    # The instance defaults an account falls back to when it has not set
    # its own timezone or language (`localization.default_timezone`,
    # `localization.default_language`). Both are hot keys: the effective
    # values resolve through `core.SystemSettings` (`SystemSettings::SPEC`),
    # and the account-settings service reads them as the server tier of
    # its default chain — see `doc/backend/settings.md`.
    record LocalizationConfig,
      default_timezone : String = "auto",
      default_language : String = "en"

    # ── Notification email config ────────────────────────────────────
    #
    # The instance-wide knobs for the notification email channel. The
    # per-account mode lives in `notifications.email` (see
    # `doc/backend/settings.md`); this section controls the delivery
    # mechanics and the instance-wide kill switch. The section is
    # optional — the defaults apply when absent.
    #
    # - `enabled` — instance-wide kill switch. When false, `Send.send`
    #   enqueues no email job and the hourly sweep marks every pending row
    #   `skipped`, so a backlog never builds up (air-gapped installs, no
    #   SMTP).
    # - `digest_cron` — the schedule of `Cron::NotificationEmailDigest`.
    #   Defaults to hourly (`"0 * * * *"`).
    # - `digest_min_age_s` — rows younger than this wait for the next
    #   digest run, so a notification created at 10:59:59 is not
    #   unread-checked one second later.
    # - `digest_max_items` — the item cap of one digest email; the rest
    #   collapse into an "and K more" line.
    # - `instant_delay_s` — the grace delay before an instant email. A user
    #   who reads the notification in-app within the window gets no email.
    #   `0` means as soon as the job runs.
    # - `max_age_hours` — rows older than this are never emailed, so a mail
    #   outage or a mode flip never dumps days of history.
    record NotificationsConfig,
      enabled : Bool = true,
      digest_cron : String = "0 * * * *",
      digest_min_age_s : Int32 = 120,
      digest_max_items : Int32 = 20,
      instant_delay_s : Int32 = 60,
      max_age_hours : Int32 = 24

    # ── Lua sandbox limits ──────────────────────────────────────────
    #
    # Defaults are cut hard: the server runs as one single-threaded
    # process, and a CPU-bound script on the event loop stalls every HTTP
    # request, WebSocket, cron task, and job for up to `time_limit_s`.
    # Deployments with heavier scripts raise the keys in
    # `config.{env}.yml`.
    record LuaConfig,
      instruction_limit : Int32 = 1_000_000,
      memory_limit_mb : Int32 = 32,
      time_limit_s : Float64 = 0.5

    # ── Hooks (domain event/schedule hooks) ──────────────────────────────
    #
    # Tuning for `Hooks::Scheduler`. Returns the defaults when the `hooks:`
    # section is absent — the section is optional; only domains that declare
    # hook entries on `core.Domain.definition.content.hooks` consume it.
    record HooksConfig,
      scheduler_poll_interval_s : Float64 = 5.0,
      lease_ttl_s : Int32 = 600

    # ── Import/export (document CSV + JSON portability) ──────────────
    #
    # Tuning for the wait mode, the import row-count guard, and document
    # export batches. The section is optional in `config.{env}.yml` — the
    # defaults apply when it is absent.
    #
    # - `wait_poll_ms` — how often a `wait=true` request polls the job row.
    # - `wait_timeout_s` — how long a `wait=true` request waits before
    #   falling back to the `202` enqueue-mode body. The job keeps
    #   running; the wait never cancels it.
    # - `max_import_rows` — the row cap of one import file. The whole
    #   file applies as one transaction, so the cap bounds the write
    #   volume one API call can pin; an import above the cap fails in the
    #   job with the limit named, before any row is written.
    # - `export_batch_rows`, `export_batch_bytes`, and
    #   `export_max_row_bytes` — the row, batch-byte, and single-row bounds
    #   for `Document::Export`.
    record ImportExportConfig,
      wait_poll_ms : Int32 = 500,
      wait_timeout_s : Int32 = 30,
      max_import_rows : Int32 = 100_000,
      export_batch_rows : Int32 = 500,
      export_batch_bytes : Int64 = 8_388_608_i64,
      export_max_row_bytes : Int64 = 8_388_608_i64

    # Bounds for one portable archive read. CLI and server boot copy these
    # values to `Domain::Portable::Archive` before they accept work.
    record PortableArchiveConfig,
      max_expanded_bytes : Int64 = 1_073_741_824_i64,
      max_entries : Int32 = 100_000,
      max_metadata_bytes : Int64 = 16_777_216_i64,
      max_document_entry_bytes : Int64 = 8_388_608_i64

    # Row and byte budgets for portable document export.
    record PortableExportConfig,
      batch_rows : Int32 = 1_000,
      batch_bytes : Int64 = 8_388_608_i64,
      max_row_bytes : Int64 = 8_388_608_i64

    # Row and byte budgets for portable bulk import and its CLI flags.
    record PortableBulkConfig,
      chunk_rows : Int32 = 5_000,
      chunk_bytes : Int64 = 16_777_216_i64,
      max_row_bytes : Int64 = 8_388_608_i64,
      cli_max_chunk_rows : Int32 = 50_000,
      cli_max_chunk_bytes : Int64 = 67_108_864_i64

    # Schedules for metrics maintenance tasks.
    record MetricsConfig,
      active_accounts_trim_cron : String = "*/5 * * * *"

    # ── Process memory (one pod per tenant) ──────────────────────────
    #
    # Bounds one server process's heap so several tenant pods share a
    # node without starving each other. The cap is applied by the Crystal
    # (Boehm) GC from `GC_MAXIMUM_HEAP_SIZE`, which the runtime reads once
    # at process start — a value set from inside the process is too late.
    # The container entrypoint therefore exports it from
    # `memory.max_heap_mb` before `exec ./facet` (see
    # `docker/backend-entrypoint.sh`), and a Kubernetes manifest sets a
    # pod `resources.limits.memory` above it to leave GC headroom. The
    # process reads the key only to log the effective cap; the GC enforces
    # the env value. `0` (the default) leaves the GC unbounded — the
    # single-tenant behaviour.
    #
    # - `max_heap_mb` — soft heap ceiling in MiB (`GC_MAXIMUM_HEAP_SIZE`).
    #   `0` disables the cap.
    record MemoryConfig,
      max_heap_mb : Int32 = 0

    # ── MCP (Model Context Protocol) resource-server limits ─────────────
    #
    # Governance knobs for the `/Api/_mcp/:role_slug` surface. The section
    # is optional in `config.{env}.yml` — defaults keep the endpoint usable
    # without configuration.
    #
    # - `max_concurrency_per_sid` — cap on in-flight MCP dispatches per
    #   session id. A request over the cap waits for a slot rather than
    #   failing, bounding pool pressure from parallel agent traffic.
    # - `max_result_rows` / `max_response_bytes` — bound row retention,
    #   tool envelopes, and the final MCP JSON-RPC body through
    #   `AgentTools::Read` and `AgentTools::Caps`. Query duration is bounded
    #   by the shared pool's `database.statement_timeout_ms` — MCP has no
    #   dedicated DB pool.
    # - `max_batch_ops` — the op-count cap of the `batch` tool's `ops`
    #   array (default 25). Over the cap the tool raises `Capped` before
    #   any transaction opens.
    record MCPConfig,
      max_concurrency_per_sid : Int32 = 4,
      max_result_rows : Int32 = 200,
      max_response_bytes : Int32 = 1_048_576,
      max_batch_ops : Int32 = 25

    # ── Sidecar (cross-doctype nested records) ──────────────────────────
    #
    # Tuning for the sidecar orphan-reconciliation cron task. The section
    # is optional in `config.{env}.yml` — the defaults keep the subsystem
    # usable without configuration.
    #
    # - `reconcile_cron` — the cron expression that schedules
    #   `Cron::SidecarReconcile`. Defaults to hourly (`"0 */1 * * *"`):
    #   minute 0 of every hour. The event-driven `SidecarSweep` subscriber
    #   handles the common path (host soft-delete tombstones the sidecars
    #   immediately); this cron is the backstop for orphans the sweep missed
    #   (a sweep delivery lost between Redis and the consumer, a host row
    #   hard-deleted by a maintenance script, etc.).
    record SidecarConfig,
      reconcile_cron : String = "0 */1 * * *"

    # ── Tombstone content retention ─────────────────────────────────────
    #
    # Tuning for the tombstone content prune cron task. The section is
    # optional in `config.{env}.yml` — the defaults keep the subsystem
    # usable without configuration.
    #
    # A delete tombstone keeps its `content`/`links`/`search` payload so
    # per-emit RBAC checks (e.g. WebSocket collection subscriptions) can
    # scope-evaluate `deleted` events. Clearing the payload is a storage
    # concern only, so the prune runs on a slow schedule.
    #
    # - `content_retention_days` — how many days a tombstone keeps its
    #   payload before `Cron::TombstoneContentPrune` clears
    #   `content`/`links`/`search`. Defaults to 30. `0` keeps every
    #   payload forever — the prune skips.
    # - `prune_cron` — the cron expression that schedules the prune task.
    #   Defaults to daily at 04:15 (`"15 4 * * *"`), offset from the
    #   sidecar reconcile runs at minute 0.
    record TombstoneConfig,
      content_retention_days : Int32 = 30,
      prune_cron : String = "15 4 * * *"

    # Returns the retention window in days for one doctype: the
    # `retention_overrides` entry for `domain.Doctype` when present,
    # otherwise `retention_days`.
    def retention_days_for(domain : String, doc_type : String) : Int32
      @mutations.retention_overrides["#{domain}.#{doc_type}"]? || @mutations.retention_days
    end

    # ── Process-cache bounds and expiry ────────────────────────────────
    #
    # Safety net for the invalidate-only process caches (doctype
    # definitions, OAuth origins, app hosts, the replication / hooks /
    # webhook registries, the currency registry). The Redis Pub/Sub fanout
    # is the fast invalidation path; `staleness_ttl_s` caps how long a
    # cache may serve data when a fanout is lost — for example a mutation
    # published while Redis was down. Without the bound such a cache would
    # serve the old data until restart.
    #
    # - Defaults to 300 s: worst-case staleness of five minutes, at the
    #   cost of one cheap rebuild query per cache per window per instance.
    # - `0` disables the bound — the fanout is then the only invalidation.
    # - Negative values fail loud at load (`load_cache`).
    #
    # Consumed through `Util::CacheFreshness`.
    #
    # The capacity keys bound the definition, role, OIDC discovery, and
    # template compile caches. `expiry_sweep_cron` schedules the process-cache
    # expiry task. Boot passes each value to its existing cache constructor or
    # `configure` method.
    record CacheConfig,
      staleness_ttl_s : Int32 = 300,
      definition_hit_capacity : Int32 = 1_024,
      definition_miss_capacity : Int32 = 256,
      role_hit_capacity : Int32 = 256,
      role_miss_capacity : Int32 = 64,
      oidc_discovery_capacity : Int32 = 128,
      oidc_discovery_ttl_s : Int32 = 300,
      template_compile_capacity : Int32 = 512,
      template_compile_source_bytes : Int64 = 1_048_576_i64,
      expiry_sweep_cron : String = "* * * * *"

    # ── WebSocket (real-time bridge) ────────────────────────────────────
    #
    # Tuning for the WebSocket bridge. The section is optional in
    # `config.{env}.yml` — the defaults keep the subsystem usable without
    # configuration.
    #
    # - `collection.max_subscribers_per_doctype` — hard cap on collection
    #   subscribers per `{domain}.{doctype}` fanout channel. A `subscribe`
    #   frame that would push the channel past the cap is rejected with an
    #   error frame; the socket stays open and the client may retry. The
    #   cap bounds the per-emit RBAC cost of collection subscriptions
    #   (see `doc/backend/websocket.md`).
    record WebsocketCollectionConfig,
      max_subscribers_per_doctype : Int32 = 32

    record WebsocketConfig,
      collection : WebsocketCollectionConfig = WebsocketCollectionConfig.new

    def initialize(*, @snapshot_every : Int32 = 10,
                   @iam : IAMConfig = IAMConfig.new,
                   @iam_redis_index_reconcile_cron : String = "0 * * * *",
                   @event : Event::Config = Event::Config.new,
                   @host : String = "localhost:3000",
                   @base_url : String = "localhost:3000",
                   @artifact_base_url : String = "localhost:3001",
                   @artifact_grant_secret : String = "",
                   @artifact_grant_secret_previous : String? = nil,
                   @artifact : Facet::Artifact::Config = Facet::Artifact::Config.new,
                   @domains : DomainsConfig = DomainsConfig.new,
                   @mail : MailConfig = MailConfig.new,
                   @assistant : Facet::Assistant::Config = Facet::Assistant::Config.new,
                   @lua : LuaConfig = LuaConfig.new,
                   @hooks : HooksConfig = HooksConfig.new,
                   @mcp : MCPConfig = MCPConfig.new,
                   @sidecar : SidecarConfig = SidecarConfig.new,
                   @tombstone : TombstoneConfig = TombstoneConfig.new,
                   @mutations : MutationsConfig = MutationsConfig.new,
                   @cache : CacheConfig = CacheConfig.new,
                   @websocket : WebsocketConfig = WebsocketConfig.new,
                   @jobs : JobsConfig = JobsConfig.new,
                   @webhook : WebhookConfig = WebhookConfig.new,
                   @secrets : Facet::Secrets::Config = Facet::Secrets::Config.new,
                   @import_export : ImportExportConfig = ImportExportConfig.new,
                   @portable_archive : PortableArchiveConfig = PortableArchiveConfig.new,
                   @portable_export : PortableExportConfig = PortableExportConfig.new,
                   @portable_bulk : PortableBulkConfig = PortableBulkConfig.new,
                   @metrics : MetricsConfig = MetricsConfig.new,
                   @memory : MemoryConfig = MemoryConfig.new,
                   @dev : DevConfig = DevConfig.new,
                   @database : DatabaseConfig = DatabaseConfig.new,
                   @logs : LogsConfig = LogsConfig.new,
                   @localization : LocalizationConfig = LocalizationConfig.new,
                   @write_limiter : Facet::WriteLimiter::Config = Facet::WriteLimiter::Config.new,
                   @notifications : NotificationsConfig = NotificationsConfig.new,
                   @packages : PackagesConfig = PackagesConfig.new,
                   @app_hosting : Facet::App::Address::Config = Facet::App::Address::Config.new,
                   @trusted_proxies : Array(String) = [] of String,)
      if !@domains.included.empty? && !@domains.excluded.empty?
        raise "Domains config error: 'included' and 'excluded' are mutually exclusive. " \
              "Set only one of them, or leave both empty to serve all domains."
      end

      # Artifacts: the grant secret and the artifact origin are hard-required.
      # An empty secret would silently sign URLs with "", leaking bytes to
      # anyone who can guess an empty HMAC — fail loud at config load time.
      if @artifact_grant_secret.empty?
        raise "Missing required config key 'artifact_grant_secret'. " \
              "Set it in config.{env}.yml or via the ARTIFACT_GRANT_SECRET env var."
      end
    end

    # Returns a copy of this config with the named fields replaced. Every
    # other field keeps its value from this instance, so a caller that changes
    # one section never drops the suite-wide, test-config values (for example
    # `secrets.bcrypt_cost`). Keep the parameter list in sync with `initialize`.
    def with(*,
             snapshot_every = @snapshot_every,
             iam = @iam,
             iam_redis_index_reconcile_cron = @iam_redis_index_reconcile_cron,
             event = @event,
             host = @host,
             base_url = @base_url,
             artifact_base_url = @artifact_base_url,
             artifact_grant_secret = @artifact_grant_secret,
             artifact_grant_secret_previous = @artifact_grant_secret_previous,
             artifact = @artifact,
             domains = @domains,
             mail = @mail,
             assistant = @assistant,
             lua = @lua,
             hooks = @hooks,
             jobs = @jobs,
             webhook = @webhook,
             mcp = @mcp,
             sidecar = @sidecar,
             tombstone = @tombstone,
             mutations = @mutations,
             cache = @cache,
             websocket = @websocket,
             secrets = @secrets,
             import_export = @import_export,
             portable_archive = @portable_archive,
             portable_export = @portable_export,
             portable_bulk = @portable_bulk,
             metrics = @metrics,
             memory = @memory,
             dev = @dev,
             database = @database,
             logs = @logs,
             localization = @localization,
             write_limiter = @write_limiter,
             notifications = @notifications,
             packages = @packages,
             app_hosting = @app_hosting,
             trusted_proxies = @trusted_proxies) : Config
      Config.new(
        snapshot_every: snapshot_every,
        iam: iam,
        iam_redis_index_reconcile_cron: iam_redis_index_reconcile_cron,
        event: event,
        host: host,
        base_url: base_url,
        artifact_base_url: artifact_base_url,
        artifact_grant_secret: artifact_grant_secret,
        artifact_grant_secret_previous: artifact_grant_secret_previous,
        artifact: artifact,
        domains: domains,
        mail: mail,
        assistant: assistant,
        lua: lua,
        hooks: hooks,
        jobs: jobs,
        webhook: webhook,
        mcp: mcp,
        sidecar: sidecar,
        tombstone: tombstone,
        mutations: mutations,
        cache: cache,
        websocket: websocket,
        secrets: secrets,
        import_export: import_export,
        portable_archive: portable_archive,
        portable_export: portable_export,
        portable_bulk: portable_bulk,
        metrics: metrics,
        memory: memory,
        dev: dev,
        database: database,
        logs: logs,
        localization: localization,
        write_limiter: write_limiter,
        notifications: notifications,
        packages: packages,
        app_hosting: app_hosting,
        trusted_proxies: trusted_proxies,
      )
    end

    # ── Singleton ───────────────────────────────────────────────────────

    @@instance : Config?

    def self.instance : Config
      @@instance ||= load
    end

    # Replaces the cached config singleton. Used by specs that need to
    # exercise config-driven tolerance windows (e.g. DPoP `iat` skew) with
    # bespoke values without rebuilding the YAML file. Production code
    # never calls this — `reset!` is the proper way to invalidate the cache.
    def self.instance=(config : Config) : Config
      @@instance = config
      config
    end

    # Reloads the config from disk (useful in tests).
    def self.reset! : Nil
      @@instance = nil
    end

    # Loads config from `config.#{APP_ENV}.yml`. The file must exist — a
    # missing environment file raises instead of falling back to another
    # environment's config (dev keys, insecure cookies, stdout mail).
    # Parsing goes through `Util::YamlInclude.parse_string` with the `!env`
    # handler so `!env NAME` scalars expand to environment variables at load
    # time (secrets stay out of the checked-in YAML). A missing variable
    # raises at load. The `!env?` handler is the optional tier: an unset
    # variable collapses the key to null and the consuming section applies
    # its own default (the AI Assistant's posture — absent vars mean the
    # assistant ships disabled, not a failed boot).
    def self.load(path : String? = nil) : Config
      path ||= resolve_config_path
      raw = Util::YamlInclude.parse_string(
        File.read(path),
        [Util::YamlTag::EnvTag.new, Util::YamlTag::EnvOptTag.new],
        source_file: path,
      )
      from_yaml_node(raw)
    end

    # Parses a YAML document into a `Config`. Separated from `load` so specs
    # can construct a `Config` from an in-memory YAML string (via
    # `YAML.parse`) and exercise the fail-loud paths without writing a
    # temporary file to disk.
    def self.from_yaml_node(raw : YAML::Any) : Config
      snapshot_every = raw["snapshot_every"]?.try(&.as_i) || 10
      iam_config = load_iam(raw)
      iam_redis_index_reconcile_cron = load_iam_redis_index_reconcile_cron(raw)
      event_config = load_event(raw)
      host = raw["host"]?.try(&.as_s) || "localhost:3000"
      base_url = read_str(raw["base_url"]?) || host
      artifact_base_url = read_str(raw["artifact_base_url"]?) || raise(
        "Missing required config key 'artifact_base_url'. " \
        "Add an 'artifact_base_url:' entry to config.{env}.yml pointing at the " \
        "separate origin that serves artifact bytes (e.g. 'https://cdn.example.tld')."
      )
      artifact_grant_secret = read_str_or_env(raw["artifact_grant_secret"]?,
        "ARTIFACT_GRANT_SECRET") || ""
      artifact_grant_secret_previous = read_str_or_env(raw["artifact_grant_secret_previous"]?,
        "ARTIFACT_GRANT_SECRET_PREVIOUS")
      artifact_config = load_artifact(raw)

      domains_config = load_domains(raw)
      mail_config = load_mail(raw)
      validate_mail_adapter(mail_config)
      assistant_config = load_assistant(raw)
      lua_config = load_lua(raw)
      hooks_config = load_hooks(raw)
      mcp_config = load_mcp(raw)
      sidecar_config = load_sidecar(raw)
      tombstone_config = load_tombstone(raw)
      mutations_config = load_mutations(raw)
      cache_config = load_cache(raw)
      websocket_config = load_websocket(raw)
      jobs_config = load_jobs(raw)
      webhook_config = load_webhook(raw)
      secrets_config = load_secrets(raw)
      import_export_config = load_import_export(raw)
      portable_archive_config = load_portable_archive(raw)
      portable_export_config = load_portable_export(raw)
      portable_bulk_config = load_portable_bulk(raw)
      metrics_config = load_metrics(raw)
      memory_config = load_memory(raw)
      dev_config = load_dev(raw)
      database_config = load_database(raw)
      logs_config = load_logs(raw)
      localization_config = load_localization(raw)
      write_limiter_config = load_write_limiter(raw)
      notifications_config = load_notifications(raw)
      packages_config = load_packages(raw)
      app_hosting_config = Facet::App::Address.parse_config(raw["app_hosting"]?)
      validate_app_hosting_hosts(app_hosting_config, host, base_url, artifact_base_url)
      trusted_proxies = load_trusted_proxies(raw)

      config = new(
        snapshot_every: snapshot_every,
        iam: iam_config,
        iam_redis_index_reconcile_cron: iam_redis_index_reconcile_cron,
        event: event_config,
        host: host,
        base_url: base_url,
        artifact_base_url: artifact_base_url,
        artifact_grant_secret: artifact_grant_secret,
        artifact_grant_secret_previous: artifact_grant_secret_previous,
        artifact: artifact_config,
        domains: domains_config,
        mail: mail_config,
        assistant: assistant_config,
        lua: lua_config,
        hooks: hooks_config,
        mcp: mcp_config,
        sidecar: sidecar_config,
        tombstone: tombstone_config,
        mutations: mutations_config,
        cache: cache_config,
        websocket: websocket_config,
        jobs: jobs_config,
        webhook: webhook_config,
        secrets: secrets_config,
        import_export: import_export_config,
        portable_archive: portable_archive_config,
        portable_export: portable_export_config,
        portable_bulk: portable_bulk_config,
        metrics: metrics_config,
        memory: memory_config,
        dev: dev_config,
        database: database_config,
        logs: logs_config,
        localization: localization_config,
        write_limiter: write_limiter_config,
        notifications: notifications_config,
        packages: packages_config,
        app_hosting: app_hosting_config,
        trusted_proxies: trusted_proxies,
      )

      # Cross-section constraint: the webhook reconcile window must stay
      # inside the jobs retention horizon. `background_jobs` rows are the
      # reconciler's dedupe authority — a window wider than retention
      # would re-enqueue delivered events whose rows are gone.
      retention_hours = jobs_config.retention_days * 24
      if webhook_config.reconcile_window_hours >= retention_hours
        raise ArgumentError.new(
          "webhook.reconcile_window_hours (#{webhook_config.reconcile_window_hours}) must stay below " \
          "jobs.retention_days (#{jobs_config.retention_days} days = #{retention_hours} hours): " \
          "terminal webhook_delivery rows are pruned after retention, and a wider reconcile window " \
          "would re-enqueue delivered events whose job rows are gone."
        )
      end

      config
    end

    # Resolves the config file path for the current environment. Fails loud
    # when `config.#{APP_ENV}.yml` does not exist — silently booting with
    # `config.dev.yml` would run prod with the dev master key, dev grant
    # secret, insecure cookies, and stdout mail.
    #
    # `FACET_CONFIG_FILE` wins when set: the explicit path an operator
    # points at a mounted file (container deploys, read-only mounts) or a
    # non-container boot that keeps configuration outside the binary tree.
    # A set-but-missing path fails loud with the path in the message —
    # falling back to the default resolution would boot with the wrong
    # file. Unset keeps the existing resolution.
    private def self.resolve_config_path : String
      if explicit = ENV["FACET_CONFIG_FILE"]?
        unless File.exists?(explicit)
          raise "FACET_CONFIG_FILE is set but the file does not exist: '#{explicit}'. " \
                "Mount or create the file, or unset FACET_CONFIG_FILE to use " \
                "'config.#{app_env}.yml' next to the binary."
        end
        return explicit
      end

      env = app_env
      path = File.join(__DIR__, "..", "config.#{env}.yml")

      unless File.exists?(path)
        raise "Missing config file for APP_ENV=#{env}: no such file '#{path}'. " \
              "Create 'config.#{env}.yml' (copy an existing config as a starting point) " \
              "or set APP_ENV to an environment that has a config file."
      end

      path
    end

    # Parses the event config from the YAML document.
    private def self.load_event(raw : YAML::Any) : Event::Config
      event_raw = raw["event"]?
      raise "Missing 'event' key in config — Redis is required. " \
            "Add an 'event:' section with at least a 'url' key." if event_raw.nil? || event_raw.raw.nil?

      Event::Config.from_yaml(event_raw)
    end

    # Reads the IAM Redis reconciliation schedule from the existing `iam:`
    # section. The schedule is a boot setting, not an IAM identity setting.
    private def self.load_iam_redis_index_reconcile_cron(raw : YAML::Any) : String
      iam_raw = raw["iam"]?
      return "0 * * * *" if iam_raw.nil? || iam_raw.raw.nil?

      read_cron(
        iam_raw["redis_index_reconcile_cron"]?,
        "0 * * * *",
        "iam.redis_index_reconcile_cron",
      )
    end

    # Parses the localization section. Both keys are validated at load —
    # fail closed like the mail adapter and the MFA enforcement: a timezone
    # the runtime cannot load and a language outside the allowlist would
    # otherwise surface as broken rendering for every account that follows
    # the server default. `auto` (follow each account's browser) is the
    # built-in default and always valid.
    private def self.load_localization(raw : YAML::Any) : LocalizationConfig
      loc_raw = raw["localization"]?
      return LocalizationConfig.new if loc_raw.nil? || loc_raw.raw.nil?

      timezone = loc_raw["default_timezone"]?.try(&.as_s) || Facet::Settings::Keys::AUTO_TIMEZONE
      unless timezone == Facet::Settings::Keys::AUTO_TIMEZONE
        begin
          Time::Location.load(timezone)
        rescue ex
          raise ArgumentError.new(
            "localization.default_timezone '#{timezone}' is not a loadable IANA timezone (#{ex.message})"
          )
        end
      end

      language = loc_raw["default_language"]?.try(&.as_s) || "en"
      unless Facet::Settings::Keys::ALLOWED_LANGUAGES.includes?(language)
        raise ArgumentError.new(
          "localization.default_language '#{language}' is not in the allowed set " \
          "(#{Facet::Settings::Keys::ALLOWED_LANGUAGES.to_a.sort.join(", ")})"
        )
      end

      LocalizationConfig.new(default_timezone: timezone, default_language: language)
    end

    # Parses the top-level `trusted_proxies:` list. Returns an empty list
    # when the key is absent — every environment then keeps its socket
    # host and ignores `X-Forwarded-For` (see `Util::ClientIp.resolve`).
    # An entry that trims to nothing fails the load: a silent empty entry
    # would read as "trust nothing" and hide a proxy that was meant to be
    # listed.
    private def self.load_trusted_proxies(raw : YAML::Any) : Array(String)
      value = raw["trusted_proxies"]?
      return [] of String if value.nil? || value.raw.nil?

      entries = value.as_a
      list = entries.compact_map do |entry|
        text = entry.as_s?.to_s.strip
        text.empty? ? nil : text
      end
      raise ArgumentError.new("trusted_proxies entries must be non-empty strings") if list.size != entries.size
      list
    end

    # Parses the domains config from the YAML document. The mutual-exclusion
    # check for `included` and `excluded` lives in `initialize`, so direct
    # construction gets the same guard as a parsed file.
    private def self.load_domains(raw : YAML::Any) : DomainsConfig
      domains_raw = raw["domains"]?
      return DomainsConfig.new if domains_raw.nil? || domains_raw.raw.nil?

      included = domains_raw["included"]?.try do |arr|
        arr.as_a.map(&.as_s)
      end || [] of String

      excluded = domains_raw["excluded"]?.try do |arr|
        arr.as_a.map(&.as_s)
      end || [] of String

      DomainsConfig.new(included: included, excluded: excluded)
    end

    # Parses the assistant config from the YAML document. Returns the default
    # config when the `assistant:` section is absent — assistant features are
    # optional and must not break config loading for runs that don't use them.
    private def self.load_assistant(raw : YAML::Any) : Facet::Assistant::Config
      Facet::Assistant::Config.from_yaml(raw["assistant"]?)
    end

    # Parses the Lua sandbox config from the YAML document. Returns the default
    # config when the `lua:` section is absent.
    private def self.load_lua(raw : YAML::Any) : LuaConfig
      lua_raw = raw["lua"]?
      return LuaConfig.new if lua_raw.nil? || lua_raw.raw.nil?

      LuaConfig.new(
        instruction_limit: read_int(lua_raw["instruction_limit"]?, 1_000_000),
        memory_limit_mb: read_int(lua_raw["memory_limit_mb"]?, 32),
        time_limit_s: read_float(lua_raw["time_limit_s"]?, 0.5),
      )
    end

    # Parses the hooks scheduler config from the YAML document. Returns the
    # default config when the `hooks:` section is absent — the section is
    # optional and only consumed by `Hooks::Scheduler`.
    private def self.load_hooks(raw : YAML::Any) : HooksConfig
      hooks_raw = raw["hooks"]?
      return HooksConfig.new if hooks_raw.nil? || hooks_raw.raw.nil?

      HooksConfig.new(
        scheduler_poll_interval_s: read_float(hooks_raw["scheduler_poll_interval_s"]?, 5.0),
        lease_ttl_s: read_int(hooks_raw["lease_ttl_s"]?, 600),
      )
    end

    # Parses the MCP governance config from the YAML document. Returns the
    # default when the `mcp:` section is absent.
    private def self.load_mcp(raw : YAML::Any) : MCPConfig
      mcp_raw = raw["mcp"]?
      return MCPConfig.new if mcp_raw.nil? || mcp_raw.raw.nil?

      MCPConfig.new(
        max_concurrency_per_sid: read_int(mcp_raw["max_concurrency_per_sid"]?, 4),
        max_result_rows: read_int(mcp_raw["max_result_rows"]?, 200),
        max_response_bytes: read_int(mcp_raw["max_response_bytes"]?, 1_048_576),
        max_batch_ops: read_int(mcp_raw["max_batch_ops"]?, 25),
      )
    end

    # Parses the sidecar subsystem config from the YAML document. Returns the
    # default `SidecarConfig` when the `sidecar:` section is absent — the
    # section is optional; only the orphan-reconciliation cron task consumes
    # it. The default cron expression is validated lazily by `Cron::Parser`
    # when the reconciliation task is registered with the scheduler.
    private def self.load_sidecar(raw : YAML::Any) : SidecarConfig
      sidecar_raw = raw["sidecar"]?
      return SidecarConfig.new if sidecar_raw.nil? || sidecar_raw.raw.nil?

      SidecarConfig.new(
        reconcile_cron: read_str(sidecar_raw["reconcile_cron"]?) || "0 */1 * * *",
      )
    end

    # Parses the secrets store config from the YAML document and fails
    # closed on a missing or short `master_key` — a config file must never
    # load without real key material.
    private def self.load_secrets(raw : YAML::Any) : Facet::Secrets::Config
      Facet::Secrets::Config.from_yaml(raw["secrets"]?).tap(&.validate!)
    end

    # Parses the import/export wait-mode config from the YAML document.
    # Returns the default when the `import_export:` section is absent —
    # the section is optional; only the enqueue routes' wait loop consumes
    # it. `wait_timeout_s` must be positive: a zero window would make every
    # wait request a no-op poll, and a negative one is a config error.
    private def self.load_import_export(raw : YAML::Any) : ImportExportConfig
      ie_raw = raw["import_export"]?
      return ImportExportConfig.new if ie_raw.nil? || ie_raw.raw.nil?

      poll_ms = read_int(ie_raw["wait_poll_ms"]?, 500)
      if poll_ms <= 0
        raise ArgumentError.new(
          "import_export.wait_poll_ms must be a positive number of " \
          "milliseconds (got #{poll_ms})"
        )
      end

      timeout_s = read_int(ie_raw["wait_timeout_s"]?, 30)
      if timeout_s <= 0
        raise ArgumentError.new(
          "import_export.wait_timeout_s must be a positive number of " \
          "seconds (got #{timeout_s})"
        )
      end

      max_rows = read_int(ie_raw["max_import_rows"]?, 100_000)
      if max_rows <= 0
        raise ArgumentError.new(
          "import_export.max_import_rows must be a positive number of " \
          "rows (got #{max_rows})"
        )
      end

      ImportExportConfig.new(
        wait_poll_ms: poll_ms,
        wait_timeout_s: timeout_s,
        max_import_rows: max_rows,
        export_batch_rows: read_positive_int(ie_raw["export_batch_rows"]?, 500, "import_export.export_batch_rows"),
        export_batch_bytes: read_positive_int64(ie_raw["export_batch_bytes"]?, 8_388_608, "import_export.export_batch_bytes"),
        export_max_row_bytes: read_positive_int64(ie_raw["export_max_row_bytes"]?, 8_388_608, "import_export.export_max_row_bytes"),
      )
    end

    # Parses the portable archive limits. Every count and byte bound must be
    # positive so a typo cannot disable a reader guard.
    private def self.load_portable_archive(raw : YAML::Any) : PortableArchiveConfig
      section = raw["portable_archive"]?
      return PortableArchiveConfig.new if section.nil? || section.raw.nil?

      PortableArchiveConfig.new(
        max_expanded_bytes: read_positive_int64(section["max_expanded_bytes"]?, 1_073_741_824, "portable_archive.max_expanded_bytes"),
        max_entries: read_positive_int(section["max_entries"]?, 100_000, "portable_archive.max_entries"),
        max_metadata_bytes: read_positive_int64(section["max_metadata_bytes"]?, 16_777_216, "portable_archive.max_metadata_bytes"),
        max_document_entry_bytes: read_positive_int64(section["max_document_entry_bytes"]?, 8_388_608, "portable_archive.max_document_entry_bytes"),
      )
    end

    # Parses the portable export batch budget.
    private def self.load_portable_export(raw : YAML::Any) : PortableExportConfig
      section = raw["portable_export"]?
      return PortableExportConfig.new if section.nil? || section.raw.nil?

      PortableExportConfig.new(
        batch_rows: read_positive_int(section["batch_rows"]?, 1_000, "portable_export.batch_rows"),
        batch_bytes: read_positive_int64(section["batch_bytes"]?, 8_388_608, "portable_export.batch_bytes"),
        max_row_bytes: read_positive_int64(section["max_row_bytes"]?, 8_388_608, "portable_export.max_row_bytes"),
      )
    end

    # Parses the portable bulk-import and CLI chunk budgets.
    private def self.load_portable_bulk(raw : YAML::Any) : PortableBulkConfig
      section = raw["portable_bulk"]?
      return PortableBulkConfig.new if section.nil? || section.raw.nil?

      PortableBulkConfig.new(
        chunk_rows: read_positive_int(section["chunk_rows"]?, 5_000, "portable_bulk.chunk_rows"),
        chunk_bytes: read_positive_int64(section["chunk_bytes"]?, 16_777_216, "portable_bulk.chunk_bytes"),
        max_row_bytes: read_positive_int64(section["max_row_bytes"]?, 8_388_608, "portable_bulk.max_row_bytes"),
        cli_max_chunk_rows: read_positive_int(section["cli_max_chunk_rows"]?, 50_000, "portable_bulk.cli_max_chunk_rows"),
        cli_max_chunk_bytes: read_positive_int64(section["cli_max_chunk_bytes"]?, 67_108_864, "portable_bulk.cli_max_chunk_bytes"),
      )
    end

    # Parses the metrics maintenance schedule.
    private def self.load_metrics(raw : YAML::Any) : MetricsConfig
      section = raw["metrics"]?
      return MetricsConfig.new if section.nil? || section.raw.nil?

      MetricsConfig.new(
        active_accounts_trim_cron: read_cron(
          section["active_accounts_trim_cron"]?,
          "*/5 * * * *",
          "metrics.active_accounts_trim_cron",
        ),
      )
    end

    # Parses the process memory config from the YAML document. Returns the
    # default when the `memory:` section is absent — the section is optional
    # and `0` leaves the GC unbounded. A negative value is a config error.
    # The value is a ceiling in MiB that the container entrypoint exports as
    # `GC_MAXIMUM_HEAP_SIZE` before the process starts; the runtime itself
    # reads the key only to log the effective cap.
    private def self.load_memory(raw : YAML::Any) : MemoryConfig
      memory_raw = raw["memory"]?
      return MemoryConfig.new if memory_raw.nil? || memory_raw.raw.nil?

      max_heap_mb = read_int(memory_raw["max_heap_mb"]?, 0)
      if max_heap_mb.negative?
        raise ArgumentError.new(
          "memory.max_heap_mb must be zero or a positive number of MiB " \
          "(got #{max_heap_mb})"
        )
      end

      MemoryConfig.new(max_heap_mb: max_heap_mb)
    end

    # Parses the database session config from the YAML document. Returns
    # the default `DatabaseConfig` when the `database:` section is absent —
    # the section is optional; the server-process statement timeout and the
    # optional cluster route table consume it.
    private def self.load_database(raw : YAML::Any) : DatabaseConfig
      database_raw = raw["database"]?
      return DatabaseConfig.new if database_raw.nil? || database_raw.raw.nil?

      timeout = read_int_or_nil(database_raw["statement_timeout_ms"]?)
      if (ms = timeout) && ms.negative?
        raise ArgumentError.new(
          "database.statement_timeout_ms must be zero or a positive number of " \
          "milliseconds (got #{ms})"
        )
      end

      cluster = load_cluster(database_raw)

      poll = read_int(database_raw["replica_poll_interval_ms"]?, 5)
      max_wait = read_int(database_raw["replica_max_wait_ms"]?, 100)
      stale_after = read_int(database_raw["replica_stale_after_ms"]?, 2000)
      trip_poll = read_int(database_raw["replica_trip_poll_interval_ms"]?, 10_000)
      sustained = read_int(database_raw["replica_trip_lag_sustained_ms"]?, 1000)
      {"replica_poll_interval_ms" => poll, "replica_max_wait_ms" => max_wait,
       "replica_stale_after_ms" => stale_after,
       "replica_trip_poll_interval_ms" => trip_poll,
       "replica_trip_lag_sustained_ms" => sustained}.each do |key, value|
        next if value.positive?
        raise ArgumentError.new(
          "database.#{key} must be a positive number of milliseconds (got #{value})"
        )
      end

      trip_lag_bytes = load_lag_ceiling(
        database_raw["replica_trip_lag_bytes"]?,
        database_raw["replica_trip_lag_ms"]?,
        "replica_trip_lag_bytes", "replica_trip_lag_ms", 30_720_000_i64)
      recover_lag_bytes = load_lag_ceiling(
        database_raw["replica_recover_lag_bytes"]?,
        database_raw["replica_recover_lag_ms"]?,
        "replica_recover_lag_bytes", "replica_recover_lag_ms", 10_240_000_i64)

      trip_after = read_int(database_raw["replica_trip_after"]?, 2)
      recover_after = read_int(database_raw["replica_recover_after"]?, 3)
      {"replica_trip_after" => trip_after, "replica_recover_after" => recover_after}.each do |key, value|
        next if value.positive?
        raise ArgumentError.new("database.#{key} must be a positive count (got #{value})")
      end

      DatabaseConfig.new(
        statement_timeout_ms: timeout,
        cluster: cluster,
        replica_poll_interval_ms: poll,
        replica_max_wait_ms: max_wait,
        replica_stale_after_ms: stale_after,
        replica_trip_poll_interval_ms: trip_poll,
        replica_trip_after: trip_after,
        replica_recover_after: recover_after,
        replica_trip_lag_bytes: trip_lag_bytes,
        replica_recover_lag_bytes: recover_lag_bytes,
        replica_trip_lag_sustained_ms: sustained,
      )
    end

    # Reads a replica lag ceiling in bytes. The `_lag_ms` keys are the
    # deprecated aliases: convert them at 1024 bytes per millisecond. Setting
    # both spellings is an error.
    private def self.load_lag_ceiling(
      bytes_raw : YAML::Any?,
      ms_raw : YAML::Any?,
      bytes_key : String,
      ms_key : String,
      default : Int64,
    ) : Int64
      bytes = read_int_or_nil(bytes_raw)
      ms = read_int_or_nil(ms_raw)
      if bytes && ms
        raise ArgumentError.new(
          "database.#{bytes_key} and database.#{ms_key} cannot both be set — use database.#{bytes_key}"
        )
      end
      source_key = if bytes
                     bytes_key
                   elsif ms
                     ms_key
                   else
                     bytes_key
                   end
      value = if bytes
                bytes.to_i64
              elsif ms
                ms.to_i64 * 1024_i64
              else
                default
              end
      unless value.positive?
        raise ArgumentError.new("database.#{source_key} must be positive (got #{value})")
      end
      value
    end

    # Parses the optional `write_limiter:` section. Absent — the default,
    # all-zero config, which means disabled: behaviour and performance are
    # identical to no limiter. Each key may be a plain scalar or an `!env`
    # link to the corresponding `FACET_WRITE_*` variable. Ranges are
    # validated here so a typo stops the boot.
    private def self.load_write_limiter(raw : YAML::Any) : Facet::WriteLimiter::Config
      wl_raw = raw["write_limiter"]?
      return Facet::WriteLimiter::Config.new if wl_raw.nil? || wl_raw.raw.nil?

      config = Facet::WriteLimiter::Config.new(
        rate: read_float(wl_raw["rate"]?, 0.0),
        burst: read_int(wl_raw["burst"]?, 0),
        bulk_rate: read_float(wl_raw["bulk_rate"]?, 0.0),
        bulk_burst: read_int(wl_raw["bulk_burst"]?, 0),
        max_concurrency: read_int(wl_raw["max_concurrency"]?, 0),
        max_wait_ms: read_int(wl_raw["max_wait_ms"]?, Facet::WriteLimiter::Config::DEFAULT_MAX_WAIT_MS),
        replicas: read_int(wl_raw["replicas"]?, 1),
      )
      config.validate!
      config
    end

    # Parses the optional `database.cluster:` section into the route-table
    # grammar (see `Facet::Database::ClusterConfig`). Absent section —
    # `nil`, the back-compat single-pool shape.
    #
    # Validation fails the load:
    # - every entry needs a `url` and a non-empty `resources` list
    # - exactly one entry carries `*`
    # - a specific resource appears in one entry only
    # - a `replica:` sub-entry needs a `url`
    private def self.load_cluster(database_raw : YAML::Any) : Database::ClusterConfig?
      cluster_raw = database_raw["cluster"]?
      return nil if cluster_raw.nil? || cluster_raw.raw.nil?

      databases_raw = cluster_raw["databases"]?
      unless databases_map = databases_raw.try(&.as_h?)
        raise ArgumentError.new(
          "database.cluster.databases must be a mapping of database entry " \
          "names (e.g. `main: {url: ..., resources: [\"*\"]}`)"
        )
      end

      entries = [] of Database::ClusterDatabase
      seen_resources = {} of String => String
      star_entries = [] of String

      databases_map.each do |name_node, entry_raw|
        name = name_node.as_s?
        if name.nil? || name.empty?
          raise ArgumentError.new("database.cluster.databases keys must be non-empty names")
        end
        unless entry_map = entry_raw.as_h?
          raise ArgumentError.new("database.cluster.databases.#{name} must be a mapping")
        end

        url = entry_map["url"]?.try(&.as_s?)
        if url.nil? || url.empty?
          raise ArgumentError.new("database.cluster.databases.#{name}.url is required")
        end

        resources = parse_cluster_resources(entry_map, name)
        star_entries << name if resources.includes?("*")
        # A specific resource must appear in one entry only. An entry may
        # carry '*' alongside its explicit resources (the grammar example
        # does) — the '*' marker and the resource claims are independent.
        resources.reject("*").each do |res|
          if holder = seen_resources[res]?
            raise ArgumentError.new(
              "database.cluster: resource '#{res}' appears in both " \
              "'#{holder}' and '#{name}' — a resource appears in one entry only"
            )
          end
          seen_resources[res] = name
        end

        replica = load_cluster_replica(entry_map, name)

        entries << Database::ClusterDatabase.new(
          name: name,
          url: url,
          resources: resources,
          initial_pool_size: read_int_or_nil(entry_map["initial_pool_size"]?),
          max_pool_size: read_int_or_nil(entry_map["max_pool_size"]?),
          checkout_timeout_s: read_float_or_nil(entry_map["checkout_timeout_s"]?),
          replica: replica,
        )
      end

      unless star_entries.size == 1
        raise ArgumentError.new(
          "database.cluster: exactly one entry must carry the '*' resource " \
          "(got #{star_entries.size}: #{star_entries.join(", ")})"
        )
      end

      Database::ClusterConfig.new(databases: entries)
    end

    private def self.parse_cluster_resources(entry_map : Hash(YAML::Any, YAML::Any), name : String) : Array(String)
      resources_raw = entry_map["resources"]?
      unless list = resources_raw.try(&.as_a?)
        raise ArgumentError.new(
          "database.cluster.databases.#{name}.resources must be a list of " \
          "resource ids (domain ids, '$' tags, or '*')"
        )
      end

      list.map do |node|
        res = node.as_s?
        if res.nil? || res.empty?
          raise ArgumentError.new(
            "database.cluster.databases.#{name}.resources must hold " \
            "non-empty strings"
          )
        end
        if res.starts_with?("$") && res.size == 1
          raise ArgumentError.new(
            "database.cluster.databases.#{name}: '$' alone is not a resource — " \
            "subsystem tags carry a name (e.g. '$artifacts')"
          )
        end
        res
      end
    end

    private def self.load_cluster_replica(entry_map : Hash(YAML::Any, YAML::Any), name : String) : Database::ClusterReplica?
      replica_raw = entry_map["replica"]?
      return nil if replica_raw.nil? || replica_raw.raw.nil?

      unless replica_map = replica_raw.as_h?
        raise ArgumentError.new(
          "database.cluster.databases.#{name}.replica must be a mapping with " \
          "a url"
        )
      end

      url = replica_map["url"]?.try(&.as_s?)
      if url.nil? || url.empty?
        raise ArgumentError.new(
          "database.cluster.databases.#{name}.replica.url is required"
        )
      end

      Database::ClusterReplica.new(
        url: url,
        initial_pool_size: read_int_or_nil(replica_map["initial_pool_size"]?),
        max_pool_size: read_int_or_nil(replica_map["max_pool_size"]?),
        checkout_timeout_s: read_float_or_nil(replica_map["checkout_timeout_s"]?),
      )
    end

    # Rejects an `app_hosting.domains` template that would claim one of
    # Facet's own hosts. The dispatcher gives Facet hosts precedence, so an
    # overlapping template would silently hide an app slug instead of
    # failing loud.
    private def self.validate_app_hosting_hosts(
      app_hosting : Facet::App::Address::Config,
      host : String,
      base_url : String,
      artifact_base_url : String,
    ) : Nil
      return unless app_hosting.enabled?
      facet_hosts = [host, base_url, artifact_base_url].compact_map do |raw_host|
        Facet::Util::Hostname.normalize(raw_host)
      end
      facet_hosts.concat(["127.0.0.1", "::1", "backend"])
      facet_hosts.uniq.each do |facet_host|
        if app_hosting.custom_host_reserved?(facet_host)
          raise ArgumentError.new(
            "app_hosting.domains matches Facet's own host '#{facet_host}'; " \
            "use a wildcard suffix that does not contain Facet hosts"
          )
        end
      end
    end

    # Parses the logging config from the YAML document. Returns the default
    # `LogsConfig` when the `logs:` section is absent — the section is
    # optional; only the explicit log setup (`Facet::Logging.setup`)
    # consumes it. Invalid values raise at load: a typo'd level or format
    # must stop the boot, not silently fall back to the defaults.
    private def self.load_logs(raw : YAML::Any) : LogsConfig
      logs_raw = raw["logs"]?
      return LogsConfig.new if logs_raw.nil? || logs_raw.raw.nil?

      format = read_str(logs_raw["format"]?) || "json"
      level = read_str(logs_raw["level"]?) || "info"
      stream = read_str(logs_raw["stream"]?) || "stdout"

      unless format == "text" || format == "json"
        raise ArgumentError.new(
          "logs.format must be 'text' or 'json' (got '#{format}')"
        )
      end

      unless ::Log::Severity.parse?(level)
        raise ArgumentError.new(
          "logs.level must be one of trace, debug, info, notice, warn, " \
          "error, fatal (got '#{level}')"
        )
      end

      unless stream == "stdout" || stream == "stderr"
        raise ArgumentError.new(
          "logs.stream must be 'stdout' or 'stderr' (got '#{stream}')"
        )
      end

      LogsConfig.new(format: format, level: level, stream: stream)
    end

    # Parses the tombstone retention config from the YAML document. Returns
    # the default `TombstoneConfig` when the `tombstone:` section is absent —
    # the section is optional; only the content prune cron task consumes it.
    # The default cron expression is validated lazily by `Cron::Parser` when
    # the prune task is registered with the scheduler.
    private def self.load_tombstone(raw : YAML::Any) : TombstoneConfig
      tombstone_raw = raw["tombstone"]?
      return TombstoneConfig.new if tombstone_raw.nil? || tombstone_raw.raw.nil?

      TombstoneConfig.new(
        content_retention_days: read_int(tombstone_raw["content_retention_days"]?, 30),
        prune_cron: read_str(tombstone_raw["prune_cron"]?) || "15 4 * * *",
      )
    end

    # Parses the process-cache bounds and expiry schedule. The section is
    # optional; the defaults apply when it is absent. A negative staleness
    # bound fails loud. Capacities, byte bounds, and the OIDC TTL must be
    # positive. `staleness_ttl_s: 0` keeps its existing disable meaning.
    private def self.load_cache(raw : YAML::Any) : CacheConfig
      cache_raw = raw["cache"]?
      return CacheConfig.new if cache_raw.nil? || cache_raw.raw.nil?

      ttl = cache_raw["staleness_ttl_s"]?.try(&.as_i) || 300
      if ttl < 0
        raise ArgumentError.new(
          "cache.staleness_ttl_s must be 0 (disabled) or a positive number of seconds (got #{ttl})"
        )
      end

      CacheConfig.new(
        staleness_ttl_s: ttl,
        definition_hit_capacity: read_positive_int(cache_raw["definition_hit_capacity"]?, 1_024, "cache.definition_hit_capacity"),
        definition_miss_capacity: read_positive_int(cache_raw["definition_miss_capacity"]?, 256, "cache.definition_miss_capacity"),
        role_hit_capacity: read_positive_int(cache_raw["role_hit_capacity"]?, 256, "cache.role_hit_capacity"),
        role_miss_capacity: read_positive_int(cache_raw["role_miss_capacity"]?, 64, "cache.role_miss_capacity"),
        oidc_discovery_capacity: read_positive_int(cache_raw["oidc_discovery_capacity"]?, 128, "cache.oidc_discovery_capacity"),
        oidc_discovery_ttl_s: read_positive_int(cache_raw["oidc_discovery_ttl_s"]?, 300, "cache.oidc_discovery_ttl_s"),
        template_compile_capacity: read_positive_int(cache_raw["template_compile_capacity"]?, 512, "cache.template_compile_capacity"),
        template_compile_source_bytes: read_positive_int64(cache_raw["template_compile_source_bytes"]?, 1_048_576, "cache.template_compile_source_bytes"),
        expiry_sweep_cron: read_cron(cache_raw["expiry_sweep_cron"]?, "* * * * *", "cache.expiry_sweep_cron"),
      )
    end

    # Parses the WebSocket bridge config from the YAML document. Returns the
    # default `WebsocketConfig` when the `websocket:` section is absent — the
    # section is optional; only the collection-subscription cap consumes it.
    private def self.load_websocket(raw : YAML::Any) : WebsocketConfig
      websocket_raw = raw["websocket"]?
      return WebsocketConfig.new if websocket_raw.nil? || websocket_raw.raw.nil?

      collection_raw = websocket_raw["collection"]?
      collection = WebsocketCollectionConfig.new
      if collection_raw && !collection_raw.raw.nil?
        collection = WebsocketCollectionConfig.new(
          max_subscribers_per_doctype: read_int(collection_raw["max_subscribers_per_doctype"]?, 32),
        )
      end

      WebsocketConfig.new(collection: collection)
    end

    # Parses the notification email config from the YAML document. Returns
    # the default `NotificationsConfig` when the `notifications:` section is
    # absent — the section is optional. A non-positive `digest_max_items`
    # fails loud (a digest with no item cap is a defect, not a policy); the
    # other bounds are validated here so a typo stops the boot.
    private def self.load_notifications(raw : YAML::Any) : NotificationsConfig
      notif_raw = raw["notifications"]?
      return NotificationsConfig.new if notif_raw.nil? || notif_raw.raw.nil?
      email_raw = notif_raw["email"]?
      return NotificationsConfig.new if email_raw.nil? || email_raw.raw.nil?

      digest_min_age_s = read_int(email_raw["digest_min_age_s"]?, 120)
      digest_max_items = read_int(email_raw["digest_max_items"]?, 20)
      instant_delay_s = read_int(email_raw["instant_delay_s"]?, 60)
      max_age_hours = read_int(email_raw["max_age_hours"]?, 24)

      raise ArgumentError.new("notifications.email.digest_min_age_s must be 0 or positive (got #{digest_min_age_s})") if digest_min_age_s < 0
      raise ArgumentError.new("notifications.email.digest_max_items must be positive (got #{digest_max_items})") if digest_max_items < 1
      raise ArgumentError.new("notifications.email.instant_delay_s must be 0 or positive (got #{instant_delay_s})") if instant_delay_s < 0
      raise ArgumentError.new("notifications.email.max_age_hours must be positive (got #{max_age_hours})") if max_age_hours < 1

      NotificationsConfig.new(
        enabled: read_bool(email_raw["enabled"]?, true),
        digest_cron: read_str(email_raw["digest_cron"]?) || "0 * * * *",
        digest_min_age_s: digest_min_age_s,
        digest_max_items: digest_max_items,
        instant_delay_s: instant_delay_s,
        max_age_hours: max_age_hours,
      )
    end

    # Parses the artifact subsystem config from the YAML document.
    # Delegates to `Artifact::Config.from_yaml`, which fails loud when the
    # `artifact:` section or its required `storage:` entry is absent or
    # malformed — a misconfigured storage must stop the boot, not surface
    # as a 500 on the first upload.
    private def self.load_artifact(raw : YAML::Any) : Facet::Artifact::Config
      Facet::Artifact::Config.from_yaml(raw["artifact"]?)
    end

    # Reads a Float64 from a YAML::Any?, with a default for missing/null.
    private def self.read_float(value : YAML::Any?, default : Float64) : Float64
      return default if value.nil? || value.raw.nil?
      value.as_f
    end

    # The environment this process boots in — the same resolution the
    # config file path uses (`config.#{env}.yml`). Public so the
    # system-settings write gate repeats the mail-adapter production gate
    # with the exact parity the loader enforces at boot.
    def self.app_env : String
      ENV["APP_ENV"]? || "dev"
    end

    # Reads a String from a YAML::Any?, treating both missing keys and
    # explicit YAML `null` values as nil.
    private def self.read_str(value : YAML::Any?) : String?
      return nil if value.nil? || value.raw.nil?
      value.as_s
    end

    # Reads a nullable String from a YAML::Any? or an ENV var, preferring
    # the YAML value when present. Used for the artifact grant secret pair
    # so production deployments can supply the secret via
    # `ARTIFACT_GRANT_SECRET` without checking it into YAML.
    private def self.read_str_or_env(value : YAML::Any?, env_key : String) : String?
      yaml_val = read_str(value)
      return yaml_val if yaml_val
      ENV[env_key]?
    end

    # Reads an Int32 from a YAML::Any?, with a default for missing/null.
    private def self.read_int(value : YAML::Any?, default : Int32) : Int32
      return default if value.nil? || value.raw.nil?
      value.as_i
    end

    # Reads an Int64 from a YAML::Any?, with a default for missing/null.
    private def self.read_int64(value : YAML::Any?, default : Int) : Int64
      return default.to_i64 if value.nil? || value.raw.nil?
      value.as_i64
    end

    # Reads a positive Int32 and names the config key on failure.
    private def self.read_positive_int(value : YAML::Any?, default : Int32, key : String) : Int32
      number = read_int(value, default)
      if number <= 0
        raise ArgumentError.new("#{key} must be a positive number (got #{number})")
      end
      number
    end

    # Reads a positive Int64 and names the config key on failure.
    private def self.read_positive_int64(value : YAML::Any?, default : Int, key : String) : Int64
      number = read_int64(value, default)
      if number <= 0
        raise ArgumentError.new("#{key} must be a positive number of bytes (got #{number})")
      end
      number
    end

    # Reads and validates a cron expression before the scheduler starts.
    private def self.read_cron(value : YAML::Any?, default : String, key : String) : String
      expression = read_str(value) || default
      begin
        Facet::Cron::Parser.new(expression)
      rescue ex : ArgumentError
        raise ArgumentError.new("#{key} must be a valid cron expression (got '#{expression}'): #{ex.message}")
      end
      expression
    end

    # Reads a nullable Int32 from a YAML::Any?, treating both missing keys
    # and explicit YAML `null` values as nil.
    private def self.read_int_or_nil(value : YAML::Any?) : Int32?
      return nil if value.nil? || value.raw.nil?
      value.as_i
    end

    # Reads a nullable Float64 from a YAML::Any?, treating both missing keys
    # and explicit YAML `null` values as nil. Accepts integer scalars too —
    # YAML documents a timeout of `2` and `2.0` the same way.
    private def self.read_float_or_nil(value : YAML::Any?) : Float64?
      return nil if value.nil? || value.raw.nil?
      raw = value.raw
      raw.as?(Int64).try { |i| return i.to_f }
      value.as_f
    end

    # Reads a Bool from a YAML::Any?, with a default for missing/null.
    private def self.read_bool(value : YAML::Any?, default : Bool) : Bool
      return default if value.nil? || value.raw.nil?
      value.as_bool
    end

    # Reads a list of non-empty strings from a YAML::Any?, with an empty
    # list for missing/null. Entries are trimmed; an entry that trims to
    # nothing fails the config load — a silent empty entry would read as
    # "allowlisted" nothing or, worse, be mistaken for a deliberate
    # wildcard. Used by the webhook `allowed_hosts` list.
    private def self.read_str_list(value : YAML::Any?) : Array(String)
      return [] of String if value.nil? || value.raw.nil?
      raw_list = value.as_a
      list = raw_list.compact_map do |entry|
        text = entry.as_s?.to_s.strip
        text.empty? ? nil : text
      end
      raise ArgumentError.new("webhook.allowed_hosts entries must be non-empty strings") if list.size != raw_list.size
      list
    end
  end
end
