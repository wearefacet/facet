# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Database helpers ──────────────────────────────────────────────────────
#
# Generic helpers for opening DB connections and managing test state.
# These are top-level (no module) so they are available in every spec.
#
# All helpers use the `Facet::Database` singleton pool which is
# initialized in `spec_helper.cr`'s `before_suite` hook.

require "uri"
require "../../src/util/script_helpers"

# Returns a short, unique suffix for test fixture names (doctype names,
# domain names, user ids). Draws from the random portion of a ULID so the
# project has a single id-generation primitive.
#
# The suffix is taken from the *random* portion of the ULID (the last 16
# chars), not the timestamp prefix. The first 10 chars of a ULID encode
# only millisecond timestamp — two calls within the same millisecond
# would produce identical 8-char prefixes. The random portion has 80 bits
# of entropy, so collisions are negligible even under tight loops.
def unique_suffix(length : Int = 8) : String
  Facet::Util::ScriptHelpers.ulid[26 - length..-1].downcase
end

# Yields a connection pinned to the current fiber. Nested `with_db` calls
# reuse the same connection (no-op).
def with_db(& : DB::Connection -> _)
  SpecResourceContext.guard_database!
  Facet::Database.with_db { |db| yield db }
end

# Opens and returns a standalone connection. The caller is responsible for
# closing it. Used when a spec needs a second independent connection (e.g.
# lock-probing) that is not part of the singleton pool.
def db_open : DB::Database
  SpecResourceContext.guard_database!
  DB.open(ENV.fetch("DATABASE_URL") { abort("DATABASE_URL is required") })
end

# Clears the mutations and projections tables for a clean slate.
#
# DELETE is much faster than TRUNCATE here: `projections` carries the
# managed indexes and FK children, so TRUNCATE has to open a new relfilenode
# for every index. The FK children (`secrets`, `auth_state`, `document_links`)
# cascade on DELETE just as TRUNCATE ... CASCADE clears them, and the tables
# use opaque text ids, so there is no sequence to restart. One simple-query
# round trip runs both statements.
def db_truncate_mutations : Nil
  with_db { |db| SeededBaseline.exec_script(db, "DELETE FROM mutations; DELETE FROM projections") }
end

# Builds an admin URL pointing to the postgres database for management ops.
def admin_database_url : String
  uri = URI.parse(ENV.fetch("DATABASE_URL"))
  uri.path = "/postgres"
  uri.to_s
end

# Truncates only the artifact tables.
def truncate_artifact_tables : Nil
  with_db &.exec("TRUNCATE artifact_references, artifact_grants, artifact_owners, artifacts RESTART IDENTITY CASCADE")
end

# Truncates the document tables and the artifact tables.
def truncate_artifact_and_document_tables : Nil
  with_db &.exec("TRUNCATE mutations, projections, artifact_references, artifact_grants, artifact_owners, artifacts RESTART IDENTITY CASCADE")
end

# Opens a DB connection and yields it along with a unique doctype identifier.
# Each invocation gets a random domain/doctype pair so tests never collide.
def with_temp_doctype(domain : String = "doc-test", doctype : String? = nil, & : DB::Connection, String, String ->)
  dt = doctype || "T#{unique_suffix}"
  with_db { |db| yield db, domain, dt }
end

# Returns the PID of the PostgreSQL backend serving `db`.
def current_pid(db : DB::Connection) : Int32
  db.query_one("SELECT pg_backend_pid()", as: Int32)
end

# Returns true when a backend session is waiting on a lock.
def lock_waiting?(db : DB::Connection, app_name : String) : Bool
  db.query_one(
    "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() " \
    "AND application_name = $1 AND wait_event_type = 'Lock'",
    app_name, as: Int64) > 0
end

# Counts live projection rows for a doctype.
def child_doctype_count(db, domain : String, doctype : String) : Int64
  db.query_one(
    "SELECT count(*) FROM projections WHERE domain = $1 AND doc_type = $2 AND deleted_at IS NULL",
    domain, doctype, as: Int64)
end

# Returns true when a live projection row exists.
def doc_exists?(db : DB::Connection, domain : String, doctype : String, id : String) : Bool
  !db.query_one?("SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
    domain, doctype, id, as: Int32).nil?
end

# Reads one replicate field from a consumer document.
def replica_field_value(db, consumer_domain : String, consumer_doctype : String, consumer_id : String, replica_field : String) : JSON::Any?
  Facet::Mutation::Client.fetch_content(db, consumer_domain, consumer_doctype, consumer_id)
    .as_h[replica_field]?
end

# Returns the suite statement timeout in milliseconds, or 0 when unset.
def suite_statement_timeout_ms : Int32
  Facet::Database.statement_timeout_ms || 0
end
