# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd
# Generates site-docs/src/content/docs/reference/config-keys.md from the YAML
# loaders: src/config.cr plus the per-section loaders it calls
# (src/iam/config.cr, src/emails/config.cr, src/event/config.cr,
# src/assistant/config.cr, src/artifact/config.cr, src/secrets/config.cr,
# src/mutation/config.cr, src/dev/config.cr, src/webhook/config.cr,
# src/jobs/config.cr, src/package/config.cr, src/app/address.cr).
# Run: make gen-docs-config-keys
#
# Mechanism: the loaders are plain code with no runtime registry, so the
# script declares one row per key (section, key, type, default, purpose) and
# verifies canonical full paths against the loaders. It tracks each subscript
# receiver to its YAML path and requires an exact two-way match with the
# declared row paths and their section prefixes. Unknown receiver shapes fail
# generation. Adding, renaming, or removing a loader key therefore fails even
# when another section uses the same leaf name. Type, default, and purpose are
# declared from the loader code and are not mechanically verified;
# `verified_at` stamps the commit they were checked against.
#
# Writes the English page and its French twin under
# site-docs/src/content/docs/fr/reference/. The French prose lives in
# scripts/gen_docs/fr_overlay/config-keys.json (see
# doc/site-docs-fr-style.md). Sections, keys, types, and defaults stay
# verbatim; purposes and the other French prose come from the overlay.

require "yaml"
require "./fr_overlay"

REPO_ROOT  = File.expand_path("../..", __DIR__)
PAGE_PATHS = {
  "en" => File.join(REPO_ROOT, "site-docs/src/content/docs/reference/config-keys.md"),
  "fr" => File.join(REPO_ROOT, "site-docs/src/content/docs/fr/reference/config-keys.md"),
}

LOADER_FILES = [
  "src/config.cr",
  "src/iam/config.cr",
  "src/emails/config.cr",
  "src/event/config.cr",
  "src/assistant/config.cr",
  "src/artifact/config.cr",
  "src/secrets/config.cr",
  "src/mutation/config.cr",
  "src/dev/config.cr",
  "src/webhook/config.cr",
  "src/jobs/config.cr",
  "src/package/config.cr",
  "src/app/address.cr",
]

READ_PATTERN            = /\b([a-z_][a-z_0-9]*)(?:\.try\(&\.)?\[\s*"([a-z_0-9]+)"\s*\]/
ASSIGNMENT_PATTERN      = /^\s*(?:(?:if|unless|elsif)\s+)?\(?\s*([a-z_][a-z_0-9]*)\s*=\s*/
CAST_ASSIGNMENT_PATTERN = /^\s*(?:(?:if|unless|elsif)\s+)?\(?\s*([a-z_][a-z_0-9]*)\s*=\s*([a-z_][a-z_0-9]*)(?:\.as_[ha]\?|\.try\(&\.as_[ha]\?\))/
NAMESPACE_PATTERN       = /^\s*(?:struct|class|module)\s+([A-Z][A-Za-z0-9_]*)/
METHOD_PATTERN          = /^\s*(?:private\s+|protected\s+)?def\s+(?:self\.)?([a-z_][a-z_0-9]*)/

record Row, section : String, key : String, type : String, default : String, purpose : String

ROWS = [
  # ── top-level keys ──────────────────────────────────────────────────────
  Row.new("", "host", "string", "\"localhost:3000\"", "Host and port the server binds to; may carry a scheme when a reverse proxy terminates TLS."),
  Row.new("", "base_url", "string", "defaults to host", "Public base URL used to build absolute links."),
  Row.new("", "artifact_base_url", "string", "required", "Origin that serves artifact bytes."),
  Row.new("", "artifact_grant_secret", "string", "required", "Signing key for artifact upload and download grants; may come from the ARTIFACT_GRANT_SECRET env var."),
  Row.new("", "artifact_grant_secret_previous", "string", "—", "Previous grant secret, still accepted during rotation; may come from the ARTIFACT_GRANT_SECRET_PREVIOUS env var."),
  Row.new("", "snapshot_every", "integer", "10", "Mutations between automatic projection snapshots."),
  Row.new("", "trusted_proxies", "string list", "[]", "Reverse-proxy addresses whose X-Forwarded-For chains the server trusts."),
  Row.new("", "app_hosting", "map", "—", "Automatic app addresses: an optional mapping whose domains list holds wildcard origin templates (one * inside a hostname label); the app slug fills it, and an entry may carry an exceptions list. See the app system doc."),
  Row.new("app_hosting", "domains", "list", "[]", "Wildcard origin templates. Each entry is a URL string or a mapping with url and optional exceptions."),
  Row.new("app_hosting.domains", "<entry>.url", "string", "required for mapping entries", "Wildcard origin URL for one mapping entry; the app slug replaces the single * in a hostname label."),
  Row.new("app_hosting.domains", "<entry>.exceptions", "string list", "[]", "Bare lowercase hostnames excluded from the generated addresses for one mapping entry; each must match its URL template."),
  # ── domains ─────────────────────────────────────────────────────────────
  Row.new("domains", "included", "string list", "[]", "Serve only these domains when set."),
  Row.new("domains", "excluded", "string list", "[]", "Serve every domain except these when set. Mutually exclusive with included."),
  # ── memory ──────────────────────────────────────────────────────────────
  Row.new("memory", "max_heap_mb", "integer", "0", "Soft heap ceiling in MiB, exported as GC_MAXIMUM_HEAP_SIZE by the entrypoint before the server starts; 0 leaves the GC unbounded."),
  # ── metrics ─────────────────────────────────────────────────────────────
  Row.new("metrics", "active_accounts_trim_cron", "string", "\"*/5 * * * *\"", "Schedule of the active-account metrics trim task."),
  # ── event ───────────────────────────────────────────────────────────────
  Row.new("event", "url", "string", "required", "Redis connection URL for the event bus; the section itself is required."),
  Row.new("event", "partitions", "integer", "16", "Stream partitions (shards) per stream."),
  Row.new("event", "maxlen", "integer", "1000000", "Approximate stream length cap; older entries are trimmed."),
  Row.new("event", "retention_seconds", "integer", "600", "Time-based eviction window for stream entries, in seconds. 0 disables the trim."),
  Row.new("event", "lag_check_cron", "string", "\"*/10 * * * *\"", "Schedule of the consumer-lag check."),
  Row.new("event", "trim_cron", "string", "\"* * * * *\"", "Schedule of the time-based stream trim."),
  Row.new("event", "lag_warn_entries", "integer", "100000", "Consumer-group lag that logs a trim-loss warning."),
  Row.new("event", "group_reconcile_cron", "string", "\"0 * * * *\"", "Schedule of the stale consumer-group reclaim."),
  Row.new("event", "group_reconcile_idle_s", "integer", "3600", "Consumer-idle floor before a stale consumer group is destroyed, in seconds."),
  Row.new("event", "generic_streams", "map list", "[]", "Generic stream retention policies; each entry names a channel and its retention window."),
  Row.new("event.generic_streams", "channel", "string", "required", "Redis channel name for one generic stream; must be non-blank and unique in the list."),
  Row.new("event.generic_streams", "retention_seconds", "integer", "required", "Time-based eviction window for this generic stream, in seconds; must be greater than 0."),
  Row.new("event.stream", "max_block_time", "number", "2.0", "Longest XREADGROUP block, in seconds."),
  Row.new("event.stream", "min_block_time", "number", "0.1", "Shortest XREADGROUP block, in seconds."),
  Row.new("event.stream", "block_time_delta", "number", "0.7", "Factor the block time adapts by."),
  Row.new("event.stream", "max_messages_count", "integer", "10", "Messages read per XREADGROUP call."),
  # ── notifications ───────────────────────────────────────────────────────
  Row.new("notifications.email", "enabled", "boolean", "true", "Send notification emails."),
  Row.new("notifications.email", "digest_cron", "string", "\"0 * * * *\"", "Schedule of the notification email digest."),
  Row.new("notifications.email", "digest_min_age_s", "integer", "120", "Minimum age of a notification before it joins a digest, in seconds."),
  Row.new("notifications.email", "digest_max_items", "integer", "20", "Maximum notifications per digest email."),
  Row.new("notifications.email", "instant_delay_s", "integer", "60", "Delay before an instant notification email, in seconds."),
  Row.new("notifications.email", "max_age_hours", "integer", "24", "Notifications older than this are dropped from the digest, in hours."),
  # ── iam ─────────────────────────────────────────────────────────────────
  Row.new("iam.jwt", "access_token_ttl", "integer", "900", "Access-token lifetime, in seconds."),
  Row.new("iam.jwt", "preview_token_ttl", "integer", "3600", "Preview-session token lifetime, in seconds; a preview session re-issues before expiry."),
  Row.new("iam.jwt", "refresh_token_ttl", "integer", "1209600", "Refresh-token lifetime, in seconds."),
  Row.new("iam.jwt", "refresh_grace_window", "integer", "10", "Seconds in which a rotated refresh token still passes."),
  Row.new("iam.jwt", "dpop_iat_future_tolerance", "integer", "10", "Accepted DPoP proof iat skew into the future, in seconds."),
  Row.new("iam.jwt", "dpop_iat_past_tolerance", "integer", "30", "Accepted DPoP proof iat skew into the past, in seconds."),
  Row.new("iam.mfa.totp", "enabled", "boolean", "true", "Offer TOTP multi-factor login."),
  Row.new("iam.mfa.totp", "window", "integer", "1", "Accepted TOTP time steps around the current one."),
  Row.new("iam.mfa.totp", "issuer", "string", "\"Facet\"", "Issuer name in the otpauth URI."),
  Row.new("iam.mfa", "enforcement", "string", "\"preferred\"", "MFA enforcement: preferred asks, always blocks un-enrolled logins."),
  Row.new("iam.auth", "mode", "string", "\"hybrid\"", "Login modes: hybrid keeps passwords, oidc_only removes them."),
  Row.new("iam", "change_password_expiration", "integer", "86400", "Lifetime of credential links (reset, invite, first credential), in seconds."),
  Row.new("iam", "invite_cooldown_seconds", "integer", "300", "Minimum delay between two invitation emails for one account, in seconds; 0 disables the guard."),
  Row.new("iam", "password_reset_cooldown_seconds", "integer", "300", "Minimum delay between two password-reset requests for one account or client IP, in seconds; 0 disables the guard."),
  Row.new("iam", "secure_cookies", "boolean", "true", "Set the Secure flag on auth cookies; disable only for plain-HTTP dev."),
  Row.new("iam", "redis_index_reconcile_cron", "string", "\"0 * * * *\"", "Schedule of the IAM Redis index reconciliation task."),
  Row.new("iam.oidc", "provision_roles", "string[]", "[]", "Roles every OIDC-provisioned account receives when its provider sets no default_role; entries are iam.Roles references."),
  Row.new("iam.service_accounts", "email_domain", "string", "\"service-acct.facet\"", "Domain appended to service-account emails: <id>@<domain> for standalone accounts and app-<slug>@<domain> for app-owned accounts; lowercase hostname with at least one dot."),
  # ── mail ────────────────────────────────────────────────────────────────
  Row.new("mail", "adapter", "string", "\"dev\"", "Delivery adapter: dev prints to stdout, smtp delivers through the smtp sub-object; production refuses dev."),
  Row.new("mail", "from_address", "string", "\"no-reply@facet.local\"", "Sender address for outbound email."),
  Row.new("mail", "from_name", "string", "\"Facet\"", "Display name on the From header."),
  Row.new("mail", "allow_dev_adapter_in_production", "boolean", "false", "Escape hatch that lets the stdout adapter boot in production."),
  Row.new("mail.smtp", "host", "string", "\"localhost\"", "SMTP server hostname; required when the adapter is smtp."),
  Row.new("mail.smtp", "port", "integer", "587", "SMTP server port."),
  Row.new("mail.smtp", "username", "string", "—", "SMTP auth username; empty for open relays."),
  Row.new("mail.smtp", "password", "string", "—", "SMTP auth password."),
  Row.new("mail.smtp", "use_tls", "boolean", "true", "Upgrade the connection with STARTTLS."),
  # ── assistant ───────────────────────────────────────────────────────────
  Row.new("assistant", "name", "string", "\"Assistant\"", "Display name shown on every assistant surface."),
  Row.new("assistant", "api_endpoint", "string", "\"https://api.openai.com/v1\"", "OpenAI-compatible API endpoint."),
  Row.new("assistant", "api_key", "string", "—", "API key for the assistant provider."),
  Row.new("assistant", "model", "string", "\"gpt-4o\"", "Model identifier."),
  Row.new("assistant", "system_prompt", "string", "—", "Default persona prompt."),
  Row.new("assistant", "max_history", "integer", "—", "Conversation turns kept in history; empty means unlimited."),
  Row.new("assistant", "max_tokens", "integer", "—", "Completion token cap; empty means no cap."),
  Row.new("assistant", "temperature", "number", "—", "Sampling temperature, 0.0 to 2.0."),
  Row.new("assistant", "auto_execute_tools", "boolean", "true", "Run registered tools without a confirmation round-trip."),
  Row.new("assistant", "include_usage", "boolean", "true", "Ask the provider for token counts on streamed turns; turn off for a provider that rejects the field."),
  Row.new("assistant", "cancel_ttl_seconds", "integer", "15", "TTL of the Redis cancel key for a streaming turn."),
  Row.new("assistant", "turn_timeout_seconds", "integer", "900", "Seconds a running agent turn may stay un-flipped before the sweep marks it failed."),
  Row.new("assistant", "turn_sweep_cron", "string", "\"*/5 * * * *\"", "Schedule of the stale-turn sweep."),
  Row.new("assistant", "usage_retention_days", "integer", "0", "Days to keep the assistant usage ledger; 0 keeps it forever."),
  Row.new("assistant", "usage_prune_cron", "string", "\"30 4 * * *\"", "Schedule of the usage-ledger prune."),
  Row.new("assistant", "max_retries", "integer", "2", "Provider attempts retried on a transient failure; 0 disables retries."),
  Row.new("assistant", "retry_base_delay_ms", "integer", "1000", "Initial exponential-backoff delay between retries, in milliseconds."),
  Row.new("assistant", "retry_max_delay_ms", "integer", "30000", "Maximum exponential-backoff delay between retries, in milliseconds."),
  # ── lua ─────────────────────────────────────────────────────────────────
  Row.new("lua", "instruction_limit", "integer", "1000000", "Lua VM instruction budget per script run."),
  Row.new("lua", "memory_limit_mb", "integer", "32", "Lua VM memory cap, in MB."),
  Row.new("lua", "time_limit_s", "number", "0.5", "Lua VM wall-clock cap, in seconds."),
  # ── hooks ───────────────────────────────────────────────────────────────
  Row.new("hooks", "scheduler_poll_interval_s", "number", "5.0", "Seconds between hook scheduler polls."),
  Row.new("hooks", "lease_ttl_s", "integer", "600", "Hook scheduler lease lifetime, in seconds."),
  # ── mcp ─────────────────────────────────────────────────────────────────
  Row.new("mcp", "max_concurrency_per_sid", "integer", "4", "In-flight MCP dispatches allowed per session id."),
  Row.new("mcp", "max_result_rows", "integer", "200", "Row cap applied to tool queries."),
  Row.new("mcp", "max_response_bytes", "integer", "1048576", "Byte cap applied to serialized tool results."),
  Row.new("mcp", "max_batch_ops", "integer", "25", "Op cap of the batch tool's ops array."),
  # ── sidecar / tombstone / mutations / cache / websocket ─────────────────
  Row.new("sidecar", "reconcile_cron", "string", "\"0 */1 * * *\"", "Schedule of the sidecar orphan-reconciliation task."),
  Row.new("tombstone", "content_retention_days", "integer", "30", "Days a deleted document keeps its payload; 0 keeps it forever."),
  Row.new("tombstone", "prune_cron", "string", "\"15 4 * * *\"", "Schedule of the tombstone content prune."),
  Row.new("mutations", "retention_days", "integer", "180", "Days of mutation history before compaction folds them into a snapshot; 0 keeps history forever."),
  Row.new("mutations", "retention_overrides", "map", "{}", "Per-doctype retention window in days, keyed by domain.Doctype."),
  Row.new("mutations", "compaction_cron", "string", "\"45 3 * * *\"", "Schedule of the mutation compaction pass."),
  Row.new("mutations", "coalesce_window_minutes", "integer", "3", "Window in which same-actor, same-channel updates fold into one mutation; 0 disables."),
  Row.new("cache", "staleness_ttl_s", "integer", "300", "Seconds a process cache may serve data after a lost invalidation fanout; 0 disables the bound."),
  Row.new("cache", "definition_hit_capacity", "integer", "1024", "Capacity of the doctype-definition cache for successful lookups."),
  Row.new("cache", "definition_miss_capacity", "integer", "256", "Capacity of the doctype-definition cache for failed lookups."),
  Row.new("cache", "role_hit_capacity", "integer", "256", "Capacity of the role cache for successful lookups."),
  Row.new("cache", "role_miss_capacity", "integer", "64", "Capacity of the role cache for failed lookups."),
  Row.new("cache", "oidc_discovery_capacity", "integer", "128", "Capacity of each OIDC discovery cache."),
  Row.new("cache", "oidc_discovery_ttl_s", "integer", "300", "Time to live of an OIDC discovery cache entry, in seconds."),
  Row.new("cache", "template_compile_capacity", "integer", "512", "Capacity of the compiled-template cache."),
  Row.new("cache", "template_compile_source_bytes", "integer", "1048576", "Maximum total source bytes retained by the compiled-template cache."),
  Row.new("cache", "expiry_sweep_cron", "string", "\"* * * * *\"", "Schedule of the process-cache expiry task."),
  Row.new("websocket.collection", "max_subscribers_per_doctype", "integer", "32", "Cap on collection subscribers per doctype fanout channel."),
  # ── jobs ────────────────────────────────────────────────────────────────
  Row.new("jobs", "poll_interval_s", "number", "5.0", "Seconds the worker waits between claim passes."),
  Row.new("jobs", "lease_ttl_s", "integer", "60", "Seconds a claimed job stays running before the lease sweep requeues it."),
  Row.new("jobs", "long_lease_ttl_s", "integer", "3600", "Lease horizon for long job kinds such as import and export, in seconds."),
  Row.new("jobs", "batch", "integer", "32", "Rows claimed per pass."),
  Row.new("jobs", "max_concurrent", "integer", "4", "Max job fibers running at once; a claim pass holds while this many run, so a heavy kind (an import) cannot multiply the process footprint. A kind's own cap (the import declares 2) tightens the next worker start."),
  Row.new("jobs", "sweep_interval_s", "number", "30.0", "Seconds between expired-lease sweeps."),
  Row.new("jobs", "retention_days", "integer", "30", "Days terminal job rows are kept."),
  Row.new("jobs", "enabled", "boolean", "true", "Start the background-job worker."),
  Row.new("jobs", "auto_backfill_on_grant", "boolean", "true", "Enqueue one replication_backfill job per consumer doctype when a domain grant activates; set false to keep the enqueue off."),
  # ── webhook ─────────────────────────────────────────────────────────────
  Row.new("webhook", "timeout_s", "integer", "10", "Connect and read timeout for one outbound POST, in seconds."),
  Row.new("webhook", "max_attempts", "integer", "5", "Delivery attempts before a delivery ends failed."),
  Row.new("webhook", "backoff_seconds", "integer list", "[10, 60, 300, 1800, 7200]", "Retry delays, in seconds."),
  Row.new("webhook", "allow_insecure_urls", "boolean", "false", "Allow non-https webhook targets when true."),
  Row.new("webhook", "allowed_hosts", "string list", "[]", "Target hosts the private-network gate passes even when they resolve private."),
  Row.new("webhook", "reconcile_cron", "string", "\"7 */1 * * *\"", "Schedule of the webhook enqueue reconciler."),
  Row.new("webhook", "reconcile_window_hours", "integer", "24", "How far back the reconciler looks; must stay below jobs.retention_days."),
  # ── secrets ─────────────────────────────────────────────────────────────
  Row.new("secrets", "master_key", "string", "required", "Base64 AES-256 key for the secret store; production supplies it via !env SECRETS_MASTER_KEY."),
  Row.new("secrets", "bcrypt_cost", "integer", "12", "Cost parameter for hash-mode payloads."),
  Row.new("secrets", "staging_ttl_seconds", "integer", "900", "TTL of staged secret handles, in seconds."),
  Row.new("secrets", "prune_after_days", "integer", "30", "Days sealed rows are kept before the prune task deletes them."),
  Row.new("secrets", "prune_cron", "string", "\"45 4 * * *\"", "Schedule of the secret-store prune."),
  # ── import_export ───────────────────────────────────────────────────────────────
  Row.new("import_export", "wait_poll_ms", "integer", "500", "Poll interval of a wait=true import or export request, in milliseconds."),
  Row.new("import_export", "wait_timeout_s", "integer", "30", "Seconds a wait=true request waits before falling back to the enqueue response."),
  Row.new("import_export", "max_import_rows", "integer", "100000", "Row cap of one import file; the job refuses a larger file with the limit named, before any row is written."),
  Row.new("import_export", "export_batch_rows", "integer", "500", "Maximum number of rows in one document-export batch."),
  Row.new("import_export", "export_batch_bytes", "integer", "8388608", "Byte budget of one document-export batch."),
  Row.new("import_export", "export_max_row_bytes", "integer", "8388608", "Maximum byte size of one exported document row."),
  # ── portable archive / export / bulk ────────────────────────────────────
  Row.new("portable_archive", "max_expanded_bytes", "integer", "1073741824", "Maximum total expanded file bytes read from one portable archive."),
  Row.new("portable_archive", "max_entries", "integer", "100000", "Maximum number of entries read from one portable archive."),
  Row.new("portable_archive", "max_metadata_bytes", "integer", "16777216", "Maximum byte size of each metadata entry in a portable archive."),
  Row.new("portable_archive", "max_document_entry_bytes", "integer", "8388608", "Maximum byte size of one JSONL line or document file in a portable archive."),
  Row.new("portable_export", "batch_rows", "integer", "1000", "Maximum number of document rows in one portable-export batch."),
  Row.new("portable_export", "batch_bytes", "integer", "8388608", "Byte budget of one portable-export batch."),
  Row.new("portable_export", "max_row_bytes", "integer", "8388608", "Maximum byte size of one row in a portable export."),
  Row.new("portable_bulk", "chunk_rows", "integer", "5000", "Maximum number of document rows in one portable bulk-import chunk."),
  Row.new("portable_bulk", "chunk_bytes", "integer", "16777216", "Byte budget of one portable bulk-import chunk."),
  Row.new("portable_bulk", "max_row_bytes", "integer", "8388608", "Maximum byte size of one row in a portable bulk import."),
  Row.new("portable_bulk", "cli_max_chunk_rows", "integer", "50000", "Maximum rows allowed in one CLI-requested portable bulk-import chunk."),
  Row.new("portable_bulk", "cli_max_chunk_bytes", "integer", "67108864", "Maximum bytes allowed in one CLI-requested portable bulk-import chunk."),
  # ── write_limiter ───────────────────────────────────────────────────────
  Row.new("write_limiter", "rate", "number", "0.0", "Interactive writes per second, per instance; 0 leaves the limiter off."),
  Row.new("write_limiter", "burst", "integer", "0", "Interactive tokens admitted at once; 0 with a positive rate means twice the rate."),
  Row.new("write_limiter", "bulk_rate", "number", "0.0", "Bulk writes per second; 0 with a positive rate shares the interactive limiter."),
  Row.new("write_limiter", "bulk_burst", "integer", "0", "Bulk tokens admitted at once; 0 with a positive bulk rate means twice the bulk rate."),
  Row.new("write_limiter", "max_concurrency", "integer", "0", "Cap on read-write transactions in flight; 0 means unlimited."),
  Row.new("write_limiter", "max_wait_ms", "integer", "2000", "Milliseconds a throttled interactive checkout may wait before a 429."),
  Row.new("write_limiter", "replicas", "integer", "1", "Number of identical Facet instances sharing the write budget; rates divide by it."),
  # ── dev ─────────────────────────────────────────────────────────────────
  Row.new("dev.domain_watch", "path", "string", "required when domain_watch is set", "Watch root: a parent directory whose children are managed bundles."),
  Row.new("dev.domain_watch", "poll_ms", "integer", "500", "Poll interval, in milliseconds; minimum 100."),
  Row.new("dev.domain_watch", "documents", "string", "\"preserve\"", "Retention mode across sync cycles: preserve keeps app-created documents, discard reseeds from the bundle."),
  # ── database ────────────────────────────────────────────────────────────
  Row.new("database", "statement_timeout_ms", "integer", "—", "PostgreSQL statement_timeout on every pooled connection of the server process; absent leaves the PG default."),
  Row.new("database", "replica_poll_interval_ms", "integer", "5", "Milliseconds between replica replay-position polls; must be positive."),
  Row.new("database", "replica_max_wait_ms", "integer", "100", "Milliseconds a read waits for the replica to replay its minimum before it reads on the primary; must be positive."),
  Row.new("database", "replica_stale_after_ms", "integer", "2000", "Milliseconds without a successful poll that mark the replica unhealthy — every read goes to the primary until a poll succeeds; must be positive."),
  Row.new("database", "replica_trip_poll_interval_ms", "integer", "10000", "Milliseconds between replica polls while the circuit breaker is open; must be positive."),
  Row.new("database", "replica_trip_after", "integer", "2", "Failed polls in a row that trip the breaker and move reads off the replica; must be positive."),
  Row.new("database", "replica_recover_after", "integer", "3", "Successful polls in a row, each at or under the recovery lag ceiling, that bring reads back to the replica; must be positive."),
  Row.new("database", "replica_trip_lag_bytes", "integer", "30720000", "Lag ceiling in WAL bytes (primary minus replica replay position): a lag above it for replica_trip_lag_sustained_ms trips the breaker; must be positive."),
  Row.new("database", "replica_recover_lag_bytes", "integer", "10240000", "Recovery lag ceiling in WAL bytes: a poll at or under it counts toward recovery; must be positive."),
  Row.new("database", "replica_trip_lag_sustained_ms", "integer", "1000", "Milliseconds the lag must stay above replica_trip_lag_bytes before the breaker trips; must be positive."),
  Row.new("database", "replica_trip_lag_ms", "integer", "—", "Deprecated alias for replica_trip_lag_bytes, converted at 1024 bytes per millisecond; set one of the two."),
  Row.new("database", "replica_recover_lag_ms", "integer", "—", "Deprecated alias for replica_recover_lag_bytes, converted at 1024 bytes per millisecond; set one of the two."),
  Row.new("database.cluster.databases", "<name>.url", "string", "required", "Connection URL of one physical database."),
  Row.new("database.cluster.databases", "<name>.resources", "string list", "required", "Resources the entry serves: domain ids, $-prefixed subsystem tags, or *."),
  Row.new("database.cluster.databases", "<name>.initial_pool_size", "integer", "—", "Initial pool size; absent leaves the driver default."),
  Row.new("database.cluster.databases", "<name>.max_pool_size", "integer", "—", "Maximum pool size; absent leaves the driver default."),
  Row.new("database.cluster.databases", "<name>.checkout_timeout_s", "number", "—", "Seconds a checkout waits for a free connection; absent leaves the driver default."),
  Row.new("database.cluster.databases", "<name>.replica.url", "string", "required when replica is set", "Read-only replica URL for the entry."),
  Row.new("database.cluster.databases", "<name>.replica.initial_pool_size", "integer", "—", "Initial replica pool size."),
  Row.new("database.cluster.databases", "<name>.replica.max_pool_size", "integer", "—", "Maximum replica pool size."),
  Row.new("database.cluster.databases", "<name>.replica.checkout_timeout_s", "number", "—", "Seconds a replica checkout waits."),
  # ── logs / localization ─────────────────────────────────────────────────
  Row.new("logs", "format", "string", "\"json\"", "Log output format: text or json."),
  Row.new("logs", "level", "string", "\"info\"", "Minimum severity bound to every source."),
  Row.new("logs", "stream", "string", "\"stdout\"", "Log output stream: stdout or stderr."),
  Row.new("localization", "default_timezone", "string", "\"auto\"", "Timezone accounts follow until they pick their own; auto follows each account's browser, any other value must be a loadable IANA name."),
  Row.new("localization", "default_language", "string", "\"en\"", "Language accounts follow until they pick their own; must be in the platform allowlist."),
  # ── artifact ────────────────────────────────────────────────────────────
  Row.new("artifact.storage", "type", "string", "\"filesystem\"", "Object storage backend: filesystem or s3; the storage entry itself is required."),
  Row.new("artifact.storage", "directory", "string", "\"tmp/uploads/dev\"", "Filesystem store directory."),
  Row.new("artifact.storage", "bucket", "string", "—", "S3 bucket; required for s3."),
  Row.new("artifact.storage", "region", "string", "—", "S3 region; required for s3."),
  Row.new("artifact.storage", "access_key_id", "string", "—", "S3 access key; may come from the S3_ACCESS_KEY_ID env var."),
  Row.new("artifact.storage", "secret_access_key", "string", "—", "S3 secret key; may come from the S3_SECRET_ACCESS_KEY env var."),
  Row.new("artifact.storage", "endpoint", "string", "—", "S3-compatible endpoint; may come from the S3_ENDPOINT env var."),
  Row.new("artifact.storage", "public", "boolean", "false", "Serve artifact bytes from a public origin when true."),
  Row.new("artifact", "prune_after_days", "integer", "30", "Days an unreferenced artifact stays eligible before the prune deletes it."),
  Row.new("artifact", "grant_ttl_seconds", "integer", "3600", "Signed download-link TTL for documents and images, in seconds."),
  Row.new("artifact", "grant_ttl_media_seconds", "integer", "21600", "Signed download-link TTL for audio and video, in seconds."),
  Row.new("artifact", "max_upload_bytes", "integer", "52428800", "Hard cap on one upload body, in bytes."),
  Row.new("artifact", "upload_grant_ttl_seconds", "integer", "300", "TTL of a signed upload URL, in seconds."),
  Row.new("artifact", "grant_prune_days", "integer", "7", "Days an expired ephemeral grant row stays before the prune deletes it; zero keeps every expired row forever."),
  Row.new("artifact", "grant_prune_cron", "string", "\"0 5 * * *\"", "Schedule of the expired-grant prune task."),
  # ── packages ────────────────────────────────────────────────────────────
  Row.new("packages", "registry_url", "string", "\"\"", "Base URL of the static signed package registry; empty (the default) keeps the marketplace off."),
  Row.new("packages", "trusted_keys", "string list", "[]", "Ed25519 public keys in PEM form the signature check accepts beside the key built into the binary."),
  Row.new("packages", "max_bytes", "integer", "262144000", "Upload cap of one package archive, in bytes; the plan, install, and upgrade routes answer 413 past it."),
  Row.new("packages", "max_entries", "integer", "10000", "Maximum number of entries in one package ZIP archive."),
  Row.new("packages", "metadata_max_bytes", "integer", "1048576", "Maximum byte size of one package metadata file or sidecar."),
  Row.new("packages", "registry_index_max_bytes", "integer", "4194304", "Maximum byte size of a registry index response or JSON input."),
  Row.new("packages", "registry_signature_max_bytes", "integer", "65536", "Maximum byte size of one detached-signature response."),
  Row.new("packages", "registry_readme_max_bytes", "integer", "1048576", "Maximum byte size of one registry README response."),
]

private def esc(text : String) : String
  text.gsub("|", "\\|")
end

# The dot path of a row, used for sorting and for the drift check.
private def row_path(row : Row) : String
  row.section.empty? ? row.key : "#{row.section}.#{row.key}"
end

private def child_path(prefix : String, key : String) : String
  prefix.empty? ? key : "#{prefix}.#{key}"
end

# Includes section prefixes so implicit map sections stay valid. Full leaf
# paths remain distinct when different sections reuse one key name.
private def canonical_paths(paths : Set(String)) : Set(String)
  canonical = Set(String).new
  paths.each do |path|
    segments = path.split('.')
    segments.size.times do |index|
      canonical << segments[0..index].join('.')
    end
  end
  canonical
end

private def declared_paths : Set(String)
  paths = Set(String).new
  ROWS.each do |row|
    path = row_path(row)
    raise "Duplicate declared config key path: #{path}" if paths.includes?(path)
    paths << path
  end
  canonical_paths(paths)
end

# Receiver prefixes that enter through method parameters. Local assignments
# extend these scopes as the loader walks into nested YAML values.
private def default_scopes(relative : String, namespace : String) : Hash(String, String)
  case relative
  when "src/config.cr"
    {
      "raw"          => "",
      "database_raw" => "database",
      "entry_raw"    => "database.cluster.databases.<name>",
      "entry_map"    => "database.cluster.databases.<name>",
    }
  when "src/iam/config.cr"
    {"raw" => "", "iam_raw" => "iam"}
  when "src/emails/config.cr"
    {"raw" => "", "smtp_raw" => "mail.smtp"}
  when "src/event/config.cr"
    raw_path = case namespace
               when "GenericStreamConfig" then "event.generic_streams"
               when "StreamConfig"        then "event.stream"
               else                            "event"
               end
    {"raw" => raw_path}
  when "src/assistant/config.cr"
    {"raw" => "assistant"}
  when "src/artifact/config.cr"
    {"raw" => "artifact", "value" => "artifact.storage"}
  when "src/secrets/config.cr"
    {"raw" => "secrets"}
  when "src/mutation/config.cr", "src/dev/config.cr", "src/webhook/config.cr",
       "src/jobs/config.cr", "src/package/config.cr"
    {"raw" => ""}
  when "src/app/address.cr"
    {
      "raw"   => "app_hosting",
      "entry" => "app_hosting.domains.<entry>",
      "node"  => "app_hosting.domains.<entry>.exceptions",
    }
  else
    raise "No loader scopes declared for #{relative}"
  end
end

# Extracts direct key-read paths from the loader source. A receiver without a
# known YAML prefix is an unknown shape and stops generation with its location.
private def extracted_paths : Set(String)
  paths = Set(String).new
  LOADER_FILES.each do |relative|
    namespace = ""
    scopes = default_scopes(relative, namespace)
    text = File.read(File.join(REPO_ROOT, relative))
    text.lines.each_with_index do |line, line_index|
      if match = line.match(NAMESPACE_PATTERN)
        namespace = match[1]
        scopes = default_scopes(relative, namespace)
        next
      end
      if line.match(METHOD_PATTERN)
        scopes = default_scopes(relative, namespace)
        next
      end

      assignment = line.match(ASSIGNMENT_PATTERN)
      assigned_name = assignment ? assignment[1] : nil
      line.scan(READ_PATTERN).each do |read_match|
        receiver = read_match[1]
        key = read_match[2]
        receiver_path = scopes[receiver]?
        unless receiver_path
          raise "Unknown loader receiver '#{receiver}' for key '#{key}' at #{relative}:#{line_index + 1}"
        end
        path = child_path(receiver_path, key)
        paths << path
        scopes[assigned_name] = path if assigned_name
      end

      if cast = line.match(CAST_ASSIGNMENT_PATTERN)
        cast_name = cast[1]
        receiver = cast[2]
        receiver_path = scopes[receiver]?
        unless receiver_path
          raise "Unknown loader cast receiver '#{receiver}' at #{relative}:#{line_index + 1}"
        end
        scopes[cast_name] = receiver_path
      end
    end
  end
  raise "No key reads extracted from the loader files" if paths.empty?
  canonical_paths(paths)
end

private def generate : Nil
  extracted = extracted_paths
  declared = declared_paths
  missing = (extracted - declared).to_a.sort
  extra = (declared - extracted).to_a.sort
  unless missing.empty?
    raise "Loader key paths the page does not declare: #{missing.join(", ")}"
  end
  unless extra.empty?
    raise "Declared key paths the loaders do not read: #{extra.join(", ")}"
  end

  rows = ROWS.sort_by { |row| {row.section, row.key} }.map do |row|
    "| #{row.section.empty? ? "(root)" : esc(row.section)} | `#{esc(row.key)}` | #{row.type} | #{esc(row.default)} | #{esc(row.purpose)} |"
  end

  # Front-matter and body reproduce the committed English page byte for byte:
  # the sidebar block and the pinned verified_at change only on re-verification.
  en_body = <<-MARKDOWN
  ---
  title: Config file keys
  description: Every config file key with its section, type, and default.
  audience: [operator]
  features: [PLT-01]
  type: reference
  sidebar:
    order: 15
  verified_at: 4c53b76d
  ---

  > Generated from `src/config.cr` and the section loaders it calls by `make gen-docs-config-keys`. Do not edit this file by hand.

  An operator edits `config.{env}.yml` and needs the exact key, its type, and its default. The table lists every key the loaders read, grouped by section. [Configuration files](/admin/configure/configuration-files/) explains the sections and how the file loads. Some limits the keys set live on the [Limits](/reference/limits/) page with their enforcement points.

  The YAML config file (`config.{env}.yml`) is the single source of truth for
  runtime configuration. `APP_ENV` picks the file; `FACET_CONFIG_FILE` names
  an explicit path. A `!env NAME` tag expands an environment variable
  anywhere in the file.

  The loaders read the keys below:

  - An absent key keeps its built-in default.
  - A required key fails the boot when missing.

  | Section | Key | Type | Default | Purpose |
  |---|---|---|---|---|
  #{rows.join("\n")}

  Some values can come from the environment instead of the file:

  - `DATABASE_URL` — the back-compat single connection pool, used when the
    `database.cluster` section is absent.
  - `ARTIFACT_GRANT_SECRET` and `ARTIFACT_GRANT_SECRET_PREVIOUS` — read when
    the matching YAML keys are absent.
  - `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_ENDPOINT` — read when the
    matching `artifact.storage` keys are absent.

    Several keys validate at load and fail the boot on a bad value. Examples:

  - `logs.level` and `logs.format`
  - `iam.mfa.enforcement` and `iam.auth.mode`
  - `webhook.reconcile_window_hours` against `jobs.retention_days`
  - the `secrets.master_key` length

  ## Related

  - [/admin/configure/configuration-files/](/admin/configure/configuration-files/)
  MARKDOWN

  ov = "config-keys"
  overlay_keys = [
    "description", "generated_note", "intro", "file_intro", "loaders_intro",
    "rule_absent", "rule_required", "env_intro", "env_database_url", "env_grant_secret",
    "env_s3", "validation_intro", "validation_logs", "validation_iam",
    "validation_webhook", "validation_master_key", "col_section", "col_key", "col_type",
    "col_default", "col_purpose", "related_heading", "related_config_files",
  ] + ROWS.map { |row| "purpose_#{row_path(row).gsub(".", "_")}" }
  GenDocs::FrOverlay.validate(ov, overlay_keys)

  fr_rows = ROWS.sort_by { |row| {row.section, row.key} }.map do |row|
    path = row_path(row)
    fr_purpose = GenDocs::FrOverlay.fetch(ov, "purpose_#{path.gsub(".", "_")}")
    "| #{row.section.empty? ? "(root)" : esc(row.section)} | `#{esc(row.key)}` | #{row.type} | #{esc(row.default)} | #{esc(fr_purpose)} |"
  end

  fr_body = <<-MARKDOWN
  ---
  title: Clés du fichier de configuration
  description: #{GenDocs::FrOverlay.fetch(ov, "description")}
  audience: [operator]
  features: [PLT-01]
  type: reference
  sidebar:
    order: 15
  verified_at: 4c53b76d
  ---

  #{GenDocs::FrOverlay.fetch(ov, "generated_note")}

  #{GenDocs::FrOverlay.fetch(ov, "intro")}

  #{GenDocs::FrOverlay.fetch(ov, "file_intro")}

  #{GenDocs::FrOverlay.fetch(ov, "loaders_intro")}
  #{GenDocs::FrOverlay.fetch(ov, "rule_absent")}
  #{GenDocs::FrOverlay.fetch(ov, "rule_required")}

  | #{GenDocs::FrOverlay.fetch(ov, "col_section")} | #{GenDocs::FrOverlay.fetch(ov, "col_key")} | #{GenDocs::FrOverlay.fetch(ov, "col_type")} | #{GenDocs::FrOverlay.fetch(ov, "col_default")} | #{GenDocs::FrOverlay.fetch(ov, "col_purpose")} |
  |---|---|---|---|---|
  #{fr_rows.join("\n")}

  #{GenDocs::FrOverlay.fetch(ov, "env_intro")}

  #{GenDocs::FrOverlay.fetch(ov, "env_database_url")}
  #{GenDocs::FrOverlay.fetch(ov, "env_grant_secret")}
  #{GenDocs::FrOverlay.fetch(ov, "env_s3")}

  #{GenDocs::FrOverlay.fetch(ov, "validation_intro")}

  #{GenDocs::FrOverlay.fetch(ov, "validation_logs")}
  #{GenDocs::FrOverlay.fetch(ov, "validation_iam")}
  #{GenDocs::FrOverlay.fetch(ov, "validation_webhook")}
  #{GenDocs::FrOverlay.fetch(ov, "validation_master_key")}

  ## #{GenDocs::FrOverlay.fetch(ov, "related_heading")}

  #{GenDocs::FrOverlay.fetch(ov, "related_config_files")}
  MARKDOWN

  {"en" => en_body, "fr" => fr_body}.each do |locale, text|
    path = PAGE_PATHS[locale]
    Dir.mkdir_p(File.dirname(path))
    File.write(path, text)
  end
  puts "wrote config-keys.md in en + fr (#{ROWS.size} keys)"
end

generate
