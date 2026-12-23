# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "uri"

# `0014_document_links` backfill — the migration seeds `document_links`
# from the live `projections.links` rows in the same transaction that
# creates the table.
#
# The spec walks the migration chain on a scratch database: every file up
# to 0013, seed link-bearing projection rows, then apply 0014 and compare
# the table against the column. A second check reverts 0014 and confirms
# the GIN index and the old state return.

DOCUMENT_LINKS_BACKFILL_DB = "facet_test_doclinks_#{Process.pid}"

private def doclinks_admin_url : String
  uri = URI.parse(ENV.fetch("DATABASE_URL"))
  uri.path = "/postgres"
  uri.to_s
end

private def doclinks_scratch_url : String
  uri = URI.parse(ENV.fetch("DATABASE_URL"))
  uri.path = "/#{DOCUMENT_LINKS_BACKFILL_DB}"
  uri.to_s
end

private def doclinks_drop_scratch : Nil
  DB.open(doclinks_admin_url) do |db|
    db.exec(
      "SELECT pg_terminate_backend(pg_stat_activity.pid) " \
      "FROM pg_stat_activity " \
      "WHERE pg_stat_activity.datname = $1 AND pid <> pg_backend_pid()",
      DOCUMENT_LINKS_BACKFILL_DB,
    )
    db.exec(%(DROP DATABASE IF EXISTS "#{DOCUMENT_LINKS_BACKFILL_DB}"))
  end
end

private def doclinks_create_scratch : Nil
  DB.open(doclinks_admin_url) do |db|
    db.exec(%(CREATE DATABASE "#{DOCUMENT_LINKS_BACKFILL_DB}"))
  end
end

private def doclinks_exec_multi(url : String, sql : String) : Nil
  DB.open(url) do |db|
    db.using_connection do |conn|
      conn.as(PG::Connection).exec_all(sql)
    end
  end
end

private def doclinks_index_exists?(url : String, index_name : String) : Bool
  DB.open(url) do |db|
    db.query_one("SELECT COUNT(*) FROM pg_indexes WHERE indexname = $1", index_name, as: Int64) > 0
  end
end

describe "0014_document_links backfill", tags: "db" do
  it "seeds document_links from the live projections.links rows" do
    original_url = ENV.fetch("DATABASE_URL")
    doclinks_drop_scratch
    doclinks_create_scratch
    scratch_url = doclinks_scratch_url

    begin
      migrations = Dir.glob(File.expand_path("../../db/migrations/*.sql", __DIR__))
        .map { |file| File.basename(file) }
        .sort!
      up_to_13 = migrations.select { |name| name < "0014" }
      migration_14 = migrations.find!(&.starts_with?("0014"))

      ENV["DATABASE_URL"] = scratch_url
      up_to_13.each do |name|
        sql = File.read(File.expand_path("../../db/migrations/#{name}", __DIR__))
        doclinks_exec_multi(scratch_url, Facet::Migrate.up_section(sql))
      end
      # 0001 creates `projections`; the runner creates `_migrations`. Mark
      # the applied files so the later `migrate:down` plan is consistent
      # with the real runner.
      DB.open(scratch_url) do |db|
        db.exec("CREATE TABLE IF NOT EXISTS _migrations (filename text PRIMARY KEY, applied_at timestamp NOT NULL DEFAULT now())")
        up_to_13.each { |name| db.exec("INSERT INTO _migrations (filename) VALUES ($1)", name) }
      end

      # Two live referrers and one tombstone, all carrying a links payload.
      DB.open(scratch_url) do |db|
        db.exec(
          "INSERT INTO projections (domain, doc_type, id, content, version, links, meta, state, deleted_at, updated_at, created_at) VALUES " \
          "('crm','Deal','d1','{}'::jsonb,1,'[\"urn:facet:crm.Account.a1\",\"urn:facet:crm.Account.a2\"]'::jsonb,'{}'::jsonb,'s1',NULL,now(),now()), " \
          "('crm','Deal','d2','{}'::jsonb,1,'[\"urn:facet:crm.Account.a1\"]'::jsonb,'{}'::jsonb,'s2',NULL,now(),now()), " \
          "('crm','Deal','d3','{}'::jsonb,1,'[\"urn:facet:crm.Account.a1\"]'::jsonb,'{}'::jsonb,'s3',now(),now(),now())",
        )
      end

      doclinks_index_exists?(scratch_url, "idx_projections_links_gin").should be_true

      # Apply 0014.
      doclinks_exec_multi(scratch_url, Facet::Migrate.up_section(File.read(File.expand_path("../../db/migrations/#{migration_14}", __DIR__))))
      DB.open(scratch_url) { |db| db.exec("INSERT INTO _migrations (filename) VALUES ($1)", migration_14) }

      DB.open(scratch_url) do |db|
        # Every live link in the column has a matching row in the table.
        missing = db.query_one(<<-SQL, as: Int64)
          SELECT count(*) FROM (
            SELECT p.domain, p.doc_type, p.id, t.urn
            FROM projections p, LATERAL jsonb_array_elements_text(p.links) AS t(urn)
            WHERE p.deleted_at IS NULL
            EXCEPT
            SELECT src_domain, src_doctype, src_id, target FROM document_links
          ) AS gap
        SQL
        missing.should eq(0)

        extra = db.query_one(<<-SQL, as: Int64)
          SELECT count(*) FROM (
            SELECT src_domain, src_doctype, src_id, target FROM document_links
            EXCEPT
            SELECT p.domain, p.doc_type, p.id, t.urn
            FROM projections p, LATERAL jsonb_array_elements_text(p.links) AS t(urn)
            WHERE p.deleted_at IS NULL
          ) AS gap
        SQL
        extra.should eq(0)

        # The tombstone contributes nothing; the two live rows give three
        # distinct (target, source) pairs.
        db.query_one("SELECT count(*) FROM document_links", as: Int64).should eq(3)
        db.query_one("SELECT count(*) FROM document_links WHERE src_id = 'd3'", as: Int64).should eq(0)
      end

      doclinks_index_exists?(scratch_url, "idx_projections_links_gin").should be_false

      # Revert 0014: the GIN index returns and the table goes away.
      down = Facet::Migrate.down_section(File.read(File.expand_path("../../db/migrations/#{migration_14}", __DIR__))).not_nil!
      doclinks_exec_multi(scratch_url, down)
      doclinks_index_exists?(scratch_url, "idx_projections_links_gin").should be_true
      DB.open(scratch_url) do |db|
        db.query_one("SELECT count(*) FROM information_schema.tables WHERE table_name = 'document_links'", as: Int64).should eq(0)
      end
    ensure
      ENV["DATABASE_URL"] = original_url
      doclinks_drop_scratch
    end
  end
end
