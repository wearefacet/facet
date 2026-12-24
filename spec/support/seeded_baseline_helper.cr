# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "yaml"

# ── Seeded baseline restore ────────────────────────────────────────────────
#
# Fast fixture re-seed for specs that need the production corpus after the
# per-example TRUNCATE. `Facet::Doctype::Seed.seed` rebuilds the corpus
# through the full mutation pipeline (~320 ms per call); this helper copies
# the seeded rows back from snapshot tables (~13 ms).
#
# The snapshot is taken in `Spec.before_suite` (spec_helper.cr) right after
# the worker database is cloned from the seeded template: one
# `spec_baseline_<table>` copy per truncated table. Each worker process owns
# its database, so snapshots are never shared or stale, and they die with
# the worker database at suite teardown.
#
# The restore is additive and idempotent, matching `Seed.seed` semantics:
# baseline rows go back with `ON CONFLICT DO NOTHING`, rows the example
# already created stay untouched. Restored rows are byte-identical to
# seeded rows. The seed no longer mints `core.CollectionView` rows (a
# doctype starts with zero views — views are user-authored), so the
# baseline carries no default views at all. Specs create the views they
# need and address them by `parent_id`, never by projection id.
#
# Use `restore_seeded_baseline` for fixture setup only. Specs that test
# `Doctype::Seed` behaviour itself (seed projection staging, viewless
# doctypes) call `Doctype::Seed.seed` directly.
module SeededBaseline
  # The tables the per-example TRUNCATE wipes. The same list builds the
  # snapshot, the restore, and the TRUNCATE statement. FK children of
  # `projections` (`secrets`, `auth_state`) are handled by the TRUNCATE's
  # CASCADE, exactly as the spec hook does.
  TABLES = %w[mutations projections agent_conversations agent_turns assistant_usage account_settings secret_staging oauth_clients]

  # Deleting small tables in one simple-query round trip is much faster than
  # TRUNCATE (`projections` has many indexes and FK children); the tables use
  # opaque text ids, so there is no sequence to restart.
  CLEAR_SQL = TABLES.map { |table| "DELETE FROM #{table}" }.join("; ")

  # Clears every table the per-example cleanup covers.
  def self.clear(db : DB::Database) : Nil
    db.using_connection { |conn| clear(conn) }
  end

  def self.clear(db : DB::Connection) : Nil
    exec_script(db, CLEAR_SQL)
  end

  # The doctypes `ensure_seed_roles_with_dependencies` registers: the core
  # definitions every IAM role scope needs plus the production role set.
  SEED_DEPENDENCY_DOCTYPES = %w[
    core.DocType core.Domain core.Comment core.Attachment core.DocumentView
    core.Currency core.DomainGrant core.Webhook core.SchematicLayout iam.Roles
  ]

  private SEED_DEPENDENCY_IDS_SQL = SEED_DEPENDENCY_DOCTYPES.map { |id| "'#{id}'" }.join(", ")

  # Copies the worker database's seeded baseline into snapshot tables.
  # Runs once per suite, before any example can truncate the corpus.
  def self.create_snapshot(db : DB::Connection) : Nil
    TABLES.each do |table|
      db.exec("DROP TABLE IF EXISTS spec_baseline_#{table}")
      db.exec("CREATE TABLE spec_baseline_#{table} AS SELECT * FROM #{table}")
    end
  end

  # True when this database owns a seeded-baseline snapshot.
  private def self.snapshot_present?(db : DB::Connection) : Bool
    db.query_one?(
      "SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = 'spec_baseline_projections'",
      as: Int32,
    ) == 1
  end

  # Restores the seeded baseline on *db*. Additive and idempotent, exactly
  # like `Seed.seed`: baseline rows are inserted with `ON CONFLICT DO
  # NOTHING` and example-created rows are left alone. The per-example
  # TRUNCATE hook provides the clean slate; when the helper runs mid-example
  # (after `ensure_domain`, account fixtures, ...), earlier fixture rows
  # must survive — the seed preserved them, and so does the restore.
  #
  # `harness.bypass_projection_triggers` must be set while the baseline
  # `mutations` rows go back in, or the projection upsert trigger re-fires
  # on all 72 rows. The GUC is set at session scope and reset in an `ensure`,
  # NOT with `SET LOCAL`: a restore inside a caller's outer transaction
  # would otherwise keep the bypass armed until that outer transaction ends
  # and silently swallow every later projection upsert in the example
  # (observed: `Draft.create` failed with `DB::NoResultsError`).
  #
  # Falls back to the real seed on databases without a snapshot (e.g. a
  # scratch database a spec repointed `DATABASE_URL` at).
  def self.restore(db : DB::Connection) : Nil
    unless snapshot_present?(db)
      Facet::Doctype::Seed.seed(db)
      return
    end

    Facet::Database.with_transaction(db, ignore_if_set: true) do |conn|
      conn.exec("SET harness.bypass_projection_triggers = 'baseline_restore'")
      conn.exec("SET harness.explicit_mutation_idx = 'baseline_restore'")
      begin
        inserts = TABLES.map { |table| "INSERT INTO #{table} SELECT * FROM spec_baseline_#{table} ON CONFLICT DO NOTHING" }
        exec_script(conn, inserts.join(";\n"))
      ensure
        conn.exec("RESET harness.bypass_projection_triggers")
        conn.exec("RESET harness.explicit_mutation_idx")
      end
    end

    # The restore bypasses the seed's per-doctype cache invalidations.
    Facet::Doctype::DefinitionStore.cache.clear
  end

  # Restores the seeded definitions and role documents that
  # `ensure_seed_roles_with_dependencies` needs. Returns false when the
  # database has no snapshot (a scratch database), so the caller falls back to
  # the seed helpers.
  def self.restore_seed_dependencies(db : DB::Connection) : Bool
    return false unless snapshot_present?(db)

    Facet::Database.with_transaction(db, ignore_if_set: true) do |conn|
      conn.exec("SET harness.bypass_projection_triggers = 'baseline_restore'")
      conn.exec("SET harness.explicit_mutation_idx = 'baseline_restore'")
      begin
        exec_script(conn, <<-SQL)
          INSERT INTO mutations SELECT * FROM spec_baseline_mutations
          WHERE (domain = 'core' AND doc_type = 'DocType' AND doc_id IN (#{SEED_DEPENDENCY_IDS_SQL}))
             OR (domain = 'core' AND doc_type = 'Domain')
             OR (domain = 'iam' AND doc_type = 'Roles')
          ON CONFLICT DO NOTHING;
          INSERT INTO projections SELECT * FROM spec_baseline_projections
          WHERE (domain = 'core' AND doc_type = 'DocType' AND id IN (#{SEED_DEPENDENCY_IDS_SQL}))
             OR (domain = 'core' AND doc_type = 'Domain')
             OR (domain = 'iam' AND doc_type = 'Roles')
          ON CONFLICT DO NOTHING
          SQL
      ensure
        conn.exec("RESET harness.bypass_projection_triggers")
        conn.exec("RESET harness.explicit_mutation_idx")
      end
    end

    Facet::Doctype::DefinitionStore.cache.clear
    true
  end

  # Runs a semicolon-separated script in one simple-query round trip when the
  # driver supports it (`PG::Connection#exec_all`).
  def self.exec_script(conn : DB::Connection, sql : String) : Nil
    if pg = conn.as?(PG::Connection)
      pg.exec_all(sql)
    else
      sql.split(';').each do |statement|
        stripped = statement.strip
        conn.exec(stripped) unless stripped.empty?
      end
    end
  end
end

# Fixture helper: brings back the seeded corpus after the per-example
# TRUNCATE. Drop-in replacement for `Facet::Doctype::Seed.seed` in specs
# that only need the corpus present.
def restore_seeded_baseline(db : DB::Connection) : Nil
  SeededBaseline.restore(db)
end

# Returns the seeded core.Currency tickers.
def seed_currency_tickers : Array(String)
  path = File.join(__DIR__, "..", "..", "data", "seeds", "core.Currency", "documents.yml")
  YAML.parse(File.read(path)).as_a.map(&.["content"]["ticker"].as_s)
end
