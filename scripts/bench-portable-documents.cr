# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Bench for the portable-domain bulk document path (see
# `doc/plans/portable-domains.md`, Step 0).
#
# Seeds a `benchsrc` domain with N `bench.Item` rows (a unique string
# field) and N `bench.Note` rows (a `reference` field read by the
# `display_name` template, an owned child via `member_of`), then measures:
#
# - **export** — `Export.stream` into a directory bundle: one snapshot
#   transaction, keyset reads, JSONL shards, flat memory;
# - **import** — `Import.call(into: "benchdst", bulk_documents: true)`:
#   the Phase A validation transaction plus the Phase B chunked writes.
#
# Each phase reports wall time and rows/s. The run reports the process
# peak RSS (`VmHWM`) and the peak single-chunk transaction duration
# (parsed from the bulk writer's `debug` chunk log).
#
# Documents travel 2N per run (one Item row and one Note row each).
# Run it against the dev database after `scripts/facet db_reset seed:dev`:
#
#   crystal run scripts/bench-portable-documents.cr -- 10000
#   crystal build --release -o tmp/bench-portable-documents \
#     scripts/bench-portable-documents.cr && tmp/bench-portable-documents 1000000
#
# The bench cleans its domains, definitions, mutation rows, and managed
# indexes up on exit. The bundle directory stays under tmp/ for
# inspection.

require "json"
require "log"
require "file_utils"
require "digest"

require "../src/config"
require "../src/database"
require "../src/migrate"
require "../src/index/retry_cli"
require "../src/domain/portable"

BENCH_SOURCE  = "benchsrc"
BENCH_TARGET  = "benchdst"
BENCH_DOMAINS = [BENCH_SOURCE, BENCH_TARGET]

# ── Environment ────────────────────────────────────────────────────────
# The same precedence rule `src/main.cr` applies: the shell wins, the
# base `.env` loads first, `.env.dev` (the default APP_ENV) overrides.
ENV["TZ"] = "UTC"
shell_keys = ENV.keys.to_set
{".env", ".env.#{ENV["APP_ENV"]? || "dev"}"}.each do |path|
  next unless File.exists?(path)
  File.read_lines(path).each do |line|
    line = line.strip
    next if line.empty? || line.starts_with?('#')
    if eq = line.index('=')
      key = line[0...eq].strip
      ENV[key] = line[(eq + 1)..].strip unless shell_keys.includes?(key)
    end
  end
end

# Captures the bulk writer's chunk log lines so the run can report the
# peak single-chunk transaction duration.
class ChunkLogBackend < Log::Backend
  getter peak_seconds : Float64 = 0.0
  getter peak_rows : Int32 = 0
  getter chunks : Int32 = 0

  def write(entry : Log::Entry) : Nil
    if md = entry.message.match(/bulk chunk committed rows=(\d+) seconds=([\d.]+)/)
      rows = md[1].to_i
      seconds = md[2].to_f
      @chunks += 1
      if seconds > @peak_seconds
        @peak_seconds = seconds
        @peak_rows = rows
      end
    end
  end

  def flush : Nil
  end
end

def peak_rss_kb : Int64
  status = File.read("/proc/self/status")
  if line = status.each_line.find(&.starts_with?("VmHWM:"))
    line.split[1].to_i64
  else
    0_i64
  end
end

# Current resident set, for the per-phase report.
def rss_now_kb : Int64
  status = File.read("/proc/self/status")
  if line = status.each_line.find(&.starts_with?("VmRSS:"))
    line.split[1].to_i64
  else
    0_i64
  end
end

# Prints the current RSS, the process peak, and the GC heap size, so a
# memory claim can be pinned to a phase instead of the whole run.
def report_rss(label : String) : Nil
  GC.collect
  gc = GC.stats
  puts "rss[%s]: current %.1f MB, peak %.1f MB, gc heap %.1f MB" % [
    label, rss_now_kb / 1024.0, peak_rss_kb / 1024.0, gc.heap_size / 1_048_576.0,
  ]
end

# Removes every trace of the bench domains: the data and mutation rows,
# the core domain/doctype/view rows (they live under `domain = 'core'`,
# keyed by content or parent link), and the managed indexes (the unique
# index is a physical partial index on the shared `projections` table).
def cleanup_bench(db : DB::Connection) : Nil
  BENCH_DOMAINS.each do |domain|
    index = Facet::Index::Naming.index_name(domain, "Item", "name", "unique_btree")
    db.exec("DROP INDEX IF EXISTS #{index}")
  end
  db.exec("DELETE FROM doctype_indexes WHERE domain = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM projections WHERE domain = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM projections WHERE domain = 'core' AND doc_type = 'Domain' AND id = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM projections WHERE domain = 'core' AND doc_type = 'DocType' AND split_part(id, '.', 1) = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM projections WHERE domain = 'core' AND doc_type IN ('DocumentView', 'CollectionView') AND split_part(meta->>'parent_id', '.', 1) = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM mutations WHERE domain = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM mutations WHERE domain = 'core' AND doc_type = 'Domain' AND doc_id = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM mutations WHERE domain = 'core' AND doc_type = 'DocType' AND split_part(doc_id, '.', 1) = ANY($1)", BENCH_DOMAINS)
  db.exec("DELETE FROM mutations WHERE domain = 'core' AND doc_type IN ('DocumentView', 'CollectionView') AND split_part(arguments->'meta'->>'parent_id', '.', 1) = ANY($1)", BENCH_DOMAINS)
end

# Seeds the bench doctypes. The doctype content `domain` field and the
# qualified ids carry the bench domain name (`benchsrc`).
def seed_definitions(db : DB::Connection) : Nil
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: BENCH_SOURCE,
    content: %({"description": "bulk bench source", "color": "#abc123"}),
    actioner_id: "system:bench",
  )
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{BENCH_SOURCE}.Item",
    content: %({
      "doctype": "Item",
      "domain": "#{BENCH_SOURCE}",
      "schema_version": 1,
      "display_name": "{{ name }}",
      "fields": {
        "name": {"type": "string", "unique": true}
      },
      "children": {
        "notes": {"doctype": "Note", "collection": true}
      }
    }),
    meta: %({"parent_id": "#{BENCH_SOURCE}"}),
    actioner_id: "system:bench",
  )
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{BENCH_SOURCE}.Note",
    content: %({
      "doctype": "Note",
      "domain": "#{BENCH_SOURCE}",
      "schema_version": 1,
      "display_name": "{{ item }}",
      "fields": {
        "body": {"type": "string"},
        "item": {"type": "reference", "doctype": "#{BENCH_SOURCE}.Item"}
      },
      "member_of": "Item",
      "aggregate_root": false
    }),
    meta: %({"parent_id": "#{BENCH_SOURCE}"}),
    actioner_id: "system:bench",
  )
end

# Seeds the N Item and N Note rows with batched direct INSERTs into
# `projections` — the bench measures export and import, not the seed, so
# the seed bypasses the mutation pipeline entirely.
def seed_documents(db : DB::Connection, n : Int32, batch : Int32 = 500) : Nil
  insert = "INSERT INTO projections " \
           "(domain, doc_type, id, content, version, links, meta, state, search, display_name, updated_at, created_at) " \
           "SELECT d.domain, d.doc_type, d.id, d.content::jsonb, 0, d.links::jsonb, '{}'::jsonb, " \
           "d.state, NULL, d.display_name, now(), now() " \
           "FROM unnest($1::text[], $2::text[], $3::text[], $4::text[], $5::text[], $6::text[], $7::text[]) " \
           "AS d(domain, doc_type, id, content, state, display_name, links)"

  domains = Array(String).new(batch)
  types = Array(String).new(batch)
  ids = Array(String).new(batch)
  contents = Array(String).new(batch)
  states = Array(String).new(batch)
  displays = Array(String).new(batch)
  links = Array(String).new(batch)

  flush = -> do
    db.exec(insert, domains, types, ids, contents, states, displays, links)
    domains.clear; types.clear; ids.clear; contents.clear
    states.clear; displays.clear; links.clear
  end

  n.times do |i|
    domains << BENCH_SOURCE; types << "Item"
    ids << "#{BENCH_SOURCE}.Item.#{i}"
    contents << %({"name": "Item #{i}"})
    states << "bench-seed"; displays << "Item #{i}"; links << "[]"
    flush.call if ids.size >= batch
  end
  n.times do |i|
    domains << BENCH_SOURCE; types << "Note"
    ids << "#{BENCH_SOURCE}.Note.#{i}"
    contents << %({"body": "note for item #{i}", "item": "#{BENCH_SOURCE}.Item.#{i}"})
    states << "bench-seed"; displays << "Item #{i}"; links << %(["#{BENCH_SOURCE}.Item.#{i}"])
    flush.call if ids.size >= batch
  end
  flush.call
end

# ── Run ────────────────────────────────────────────────────────────────

n = (ARGV[0]? || "10000").to_i
raise "N must be positive" unless n > 0
documents = 2 * n

Facet::Database.init
backend = ChunkLogBackend.new
Log.builder.bind("facet.domain.portable.bulk_documents", :debug, backend)

bundle_dir = File.expand_path("tmp/bench-bundle", Dir.current)
FileUtils.rm_r(bundle_dir) if Dir.exists?(bundle_dir)

begin
  Facet::Database.with_db do |db|
    cleanup_bench(db)

    t = Time.instant
    seed_definitions(db)
    seed_documents(db, n)
    puts "seed:      #{documents} documents in #{(Time.instant - t).total_seconds.round(2)}s"
    report_rss("after seed")

    # Export — the streaming path under one snapshot transaction.
    t = Time.instant
    writer = Facet::Domain::Portable::Archive::StreamWriter.new(bundle_dir)
    begin
      result = Facet::Domain::Portable::Export.stream(
        db, BENCH_SOURCE, omit_secrets: false, writer: writer)
      raise "export failed: #{result}" if result.is_a?(Facet::ServiceError)
    ensure
      writer.close
    end
    export_seconds = (Time.instant - t).total_seconds
    puts "export:    #{documents} rows in #{export_seconds.round(2)}s " \
         "(#{(documents / export_seconds).round(0)} rows/s)"
    report_rss("after export")

    # Import — the two-phase bulk path on a fresh target.
    bundle = Facet::Domain::Portable::Archive.read(bundle_dir)
    begin
      Facet::Index::Manager.synchronous = true
      t = Time.instant
      outcome = Facet::Domain::Portable::Import.call(
        db, bundle, into: BENCH_TARGET, bulk_documents: true)
      import_seconds = (Time.instant - t).total_seconds
      raise "import failed: #{outcome.message}" if outcome.is_a?(Facet::ServiceError)
      puts "import:    #{documents} rows in #{import_seconds.round(2)}s " \
           "(#{(documents / import_seconds).round(0)} rows/s)"
      report_rss("after import")
    ensure
      bundle.close
      Facet::Index::Manager.synchronous = false
      unless Facet::Index::Manager.wait_for_pending_fibers
        puts "warning: background index fibers did not drain"
      end
      Facet::Index::RetryCLI.retry_all(db, quiet: true)
    end

    # Verification — the target holds every row.
    landed = db.query_one(
      "SELECT count(*) FROM projections WHERE domain = $1 AND deleted_at IS NULL",
      BENCH_TARGET, as: Int64)
    raise "import lost rows: #{landed} != #{documents}" unless landed == documents

    puts "chunks:    #{backend.chunks}, peak chunk transaction: #{backend.peak_seconds.round(3)}s " \
         "(#{backend.peak_rows} rows)"
    puts "peak RSS:  #{(peak_rss_kb / 1024.0).round(1)} MB"
    puts "bundle:    #{bundle_dir} (left in place for inspection)"
  end
ensure
  begin
    Facet::Database.with_db { |db| cleanup_bench(db) }
  rescue ex
    puts "warning: bench cleanup failed: #{ex.message}"
  end
end
