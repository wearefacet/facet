# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "file_utils"
require "../../src/database"
require "../../src/config"
require "../../src/doctype"
require "../../src/doctype/seed"
require "../../src/domain/scratch"
require "../../src/domain/portable"
require "../../src/mutation/client"
require "../../src/dev/domain_watcher"

# Specs for `Facet::Dev::DomainWatcher`. The watcher is driven synchronously
# through `sync_now` — one call
# is one poll tick — so the examples are deterministic without sleeping on
# the real poll loop. The fibre lifecycle (start/stop) is exercised once.
#
# Each example re-seeds the core doctypes (the global truncation wipes
# them) and builds its own watch root under the OS tempdir. Bundles are
# produced by exporting a small seeded live domain — the same round-trip
# the real workflow uses — so the on-disk layout is always the genuine
# export format.

# ── Log capture ─────────────────────────────────────────────────────────────

WATCHER_LOGS = [] of Log::Entry

private class WatcherLogBackend < ::Log::Backend
  # Synchronous dispatch: `write` must run on the emitting fiber — async
  # dispatch could land the cycle's last entry after the example already
  # asserted on the capture (the same rule `SyncLogBackend` and
  # `SpecLogCapture` hold).
  def initialize(@sink : Array(Log::Entry))
    super(::Log::DispatchMode::Sync)
  end

  def write(entry : Log::Entry) : Nil
    @sink << entry
  end
end

# Captures every `facet.dev.domain_watcher` log line for the suite. Bound
# in `Spec.before_suite` — the spec DSL's `log_setup` clears the builder
# after file load, so a file-load-time bind would be wiped. The source is
# watcher-only, so the binding never affects other specs.
Spec.before_suite do
  Log.builder.bind("facet.dev.domain_watcher", Log::Severity::Info, WatcherLogBackend.new(WATCHER_LOGS))
end

# ── Helpers ─────────────────────────────────────────────────────────────────

# Re-registers the core doctypes the global truncation wiped.
def watcher_reseed_core(db)
  restore_seeded_baseline(db)
  Facet::Doctype::DefinitionStore.cache.clear
end

# Seeds a small live domain `name` with the given doctypes (one `name`
# string field each).
def watcher_seed_domain(db, domain, doctypes = ["Widget"])
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: domain,
    content: %({"description": "watch #{domain}", "color": "#123456"}),
    actioner_id: "system:test",
  )
  doctypes.each do |doctype|
    Facet::Mutation::Client.create(
      db, "core", "DocType",
      doc_id: "#{domain}.#{doctype}",
      content: %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "aggregate_root": true, "search": "{{ name }}", "fields": {"name": {"type": "string"}}}),
      meta: %({"parent_id": "#{domain}"}),
      actioner_id: "system:test",
    )
  end
end

# Seeds a live domain whose doctype carries the given fields JSON — the
# same raw-mutation shape `watcher_seed_domain` uses, with a caller-chosen
# field set so a bundle can carry a replicate edge.
def watcher_seed_edge_domain(db, domain : String, doctype : String, fields : String, search_field : String = "name") : Nil
  Facet::Mutation::Client.create(
    db, "core", "Domain",
    doc_id: domain,
    content: %({"description": "watch #{domain}", "color": "#123456"}),
    actioner_id: "system:test",
  )
  Facet::Mutation::Client.create(
    db, "core", "DocType",
    doc_id: "#{domain}.#{doctype}",
    content: %({"doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1, "aggregate_root": true, "search": "{{ #{search_field} }}", "fields": #{fields}}),
    meta: %({"parent_id": "#{domain}"}),
    actioner_id: "system:test",
  )
end

# The grant under `producer` admitting `consumer`, or `nil`. Matches both
# consumer_domain shapes the filing writes (qualified) and a hand-authored
# grant (bare).
def watcher_grant_for(db, producer : String, consumer : String) : JSON::Any?
  db.query_one?(
    "SELECT content FROM projections WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
    "AND deleted_at IS NULL AND meta->>'parent_id' = $1 " \
    "AND content->>'consumer_domain' IN ($2, 'core.Domain.' || $2)",
    producer, consumer, as: JSON::Any)
end

# Creates a document through the app path (direct mutation write) with a
# caller-chosen id, so examples can assert on it precisely.
def watcher_create_doc(db, domain, doctype, doc_id, content)
  Facet::Mutation::Client.create(
    db, domain, doctype,
    doc_id: doc_id,
    content: content,
    actioner_id: "system:test",
  )
end

# Counts granted advisory locks that make up the DDL gate's single-bigint
# key, database-wide. `pg_locks` stores the key split into `classid` (high
# 32 bits) and `objid` (low 32 bits, `objsubid` 1) — the full key does not
# fit `objid`'s oid type.
def ddl_gate_lock_count(db, session : Bool = true)
  key = Facet::Index::Manager::DDL_LOCK_KEY
  db.query_one(
    "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted " \
    "AND classid = $1::oid AND objid = $2::oid AND objsubid = 1 " \
    "AND (NOT $3 OR pid = pg_backend_pid())",
    (key >> 32) & 0xFFFFFFFF, key & 0xFFFFFFFF, session,
    as: Int64,
  )
end

# Exports the live domain `domain` as a bundle directory under `root` and
# returns the bundle path.
def watcher_write_bundle(db, domain, root) : String
  result = Facet::Domain::Portable::Export.call(db, domain, with_documents: true)
  result = result.as(Facet::Domain::Portable::Export::Result)
  begin
    path = File.join(root, domain)
    Facet::Domain::Portable::Archive.write(result.bundle, path)
    path
  ensure
    result.bundle.close
  end
end

def watcher_build(root, documents : Facet::Config::DocumentsMode = Facet::Config::DocumentsMode::Preserve) : Facet::Dev::DomainWatcher
  Facet::Dev::DomainWatcher.new(
    Facet::Config::DomainWatchConfig.new(path: root, poll_ms: 100, documents: documents),
  )
end

# One poll tick. Two ticks are the minimum for a child to cycle (debounce).
def watcher_polls(watcher, times = 2) : Nil
  times.times { watcher.sync_now }
end

# Rewrites a bundle file. The watcher's fingerprint is content-addressed,
# so any content change is seen on the next poll — no mtime spacing needed.
def watcher_touch_file(path : String, content : String) : Nil
  File.write(path, content)
end

def watcher_mutations(db, domain, doc_type, doc_id) : Int64
  db.query_one(
    "SELECT count(*) FROM mutations WHERE domain = $1 AND doc_type = $2 AND doc_id = $3",
    domain, doc_type, doc_id, as: Int64)
end

# Writes a `role_templates/{name}.yml` entry into an exported bundle
# folder. JSON is valid YAML, so the entry body can be a JSON literal —
# the reader round-trips it like any entry file.
def watcher_write_template(bundle_path : String, name : String, on_path : String, action : String = "read") : Nil
  Dir.mkdir_p(File.join(bundle_path, "role_templates"))
  File.write(File.join(bundle_path, "role_templates", "#{name}.yml"), %({
    "content": {
      "name": #{name.to_json},
      "label": #{name.to_json},
      "description": "template #{name}",
      "permissions": [{"action": #{action.to_json}, "on": #{on_path.to_json}}],
      "visible_tags": {"*.*": ["default"]}
    },
    "meta": {}
  }))
end

# The live stored content of `iam.RoleTemplate.<name>`, or `nil`.
def watcher_template_row(db, name : String) : JSON::Any?
  db.query_one?("SELECT content FROM projections WHERE domain = 'iam' AND doc_type = 'RoleTemplate' AND id = $1 AND deleted_at IS NULL", "iam.RoleTemplate.#{name}", as: JSON::Any)
end

def watcher_reproject_touches(db, qualified_doctype) : Int64
  db.query_one(
    "SELECT count(*) FROM mutations WHERE domain = 'core' AND doc_type = 'DocType' AND doc_id = $1 AND actioner_id = 'system:reproject'",
    qualified_doctype, as: Int64)
end

def watcher_search_for(db, doc_id) : String?
  db.query_one("SELECT search FROM projections WHERE id = $1", doc_id, as: String?)
end

def watcher_live?(db, domain, doc_type, id) : Bool
  !db.query_one?(
    "SELECT 1 FROM projections WHERE domain = $1 AND doc_type = $2 AND id = $3 AND deleted_at IS NULL",
    domain, doc_type, id, as: Int32).nil?
end

# Creates a fresh watch root for the example and removes it afterwards.
def with_watch_root(& : String ->) : Nil
  root = File.join(Dir.tempdir, "facet-dev-watch-#{unique_suffix}")
  Dir.mkdir_p(root)
  begin
    yield root
  ensure
    FileUtils.rm_r(root) if Dir.exists?(root)
  end
end

# Full YAML document for `Config.from_yaml_node` (the loader's required
# keys) with an optional `dev:` section appended.
def watcher_config_yaml(dev_section : String? = nil) : YAML::Any
  yaml = <<-YAML
    event:
      url: "redis://localhost:6379/1"
    artifact_base_url: "http://localhost:3001"
    artifact_grant_secret: "test-grant-secret"
    artifact:
      storage:
        type: filesystem
        directory: tmp/uploads/test/store
    secrets:
      master_key: "j6v38U28kkx2TJnNc1azCe1PMsUt8IGoGV7GLRv1exk="
    YAML
  yaml += "\n" + dev_section if dev_section
  YAML.parse(yaml)
end

# ── Specs ───────────────────────────────────────────────────────────────────

module Facet
  describe Dev::DomainWatcher, tags: "db" do
    before_each do
      WATCHER_LOGS.clear
    end
    describe ".allowed?" do
      it "refuses the production environment" do
        Dev::DomainWatcher.allowed?("production").should be_false
      end

      it "allows every non-production environment" do
        Dev::DomainWatcher.allowed?("dev").should be_true
        Dev::DomainWatcher.allowed?("test").should be_true
      end
    end

    describe "root scan and first sync" do
      it "discovers bundle children, applies them fresh on the second poll, and ignores children without a bundle.yml" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_seed_domain(db, "bcrm")
            watcher_write_bundle(db, "aorders", root)
            watcher_write_bundle(db, "bcrm", root)
            Dir.mkdir_p(File.join(root, "notes"))

            # The target domains must be absent: the first sync is a fresh
            # import, not a replace.
            Facet::Domain::Scratch.dispose!(db, "aorders")
            Facet::Domain::Scratch.dispose!(db, "bcrm")

            watcher = watcher_build(root)

            # First poll — debounce holds, nothing cycles yet.
            watcher.sync_now
            watcher_live?(db, "core", "Domain", "aorders").should be_false
            watcher_live?(db, "core", "Domain", "bcrm").should be_false

            # Second poll — the fingerprint is stable, both children cycle.
            watcher.sync_now
            watcher_live?(db, "core", "Domain", "aorders").should be_true
            watcher_live?(db, "core", "Domain", "bcrm").should be_true
            watcher_live?(db, "core", "DocType", "aorders.Widget").should be_true
            watcher_live?(db, "core", "DocType", "bcrm.Widget").should be_true
          end
        end
      end

      it "warns and skips polling when the watch root is gone" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")
            FileUtils.rm_r(root)

            watcher = watcher_build(root)
            watcher.sync_now

            watcher_live?(db, "core", "Domain", "aorders").should be_false
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("watch root '#{root}' is gone")) }.should be_true
          end
        end
      end

      # The sync cycle runs the teardown's inline `DROP INDEX` inside its
      # transaction. Without the DDL gate held across that transaction, a
      # background CREATE INDEX CONCURRENTLY fiber mid-build on `projections`
      # turns every teardown unit into a 40P01 deadlock (the dev-loop storm:
      # each unit retried three times, the cycle rolled back, the next save
      # repeated it). Two observable invariants guard the fix: the cycle's
      # connection holds the gate's session advisory lock while the cycle
      # runs, and the gate is fully released once the cycle returns — a
      # leaked session lock would stall every later DDL unit for that
      # pooled connection's lifetime.
      it "holds the DDL gate while a cycle runs and releases it after" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            probe = db_open
            probe_conn = probe.checkout
            begin
              watcher = watcher_build(root)

              # The probe polls `pg_locks` from a standalone connection while
              # the cycle runs on this fiber. The gate window spans the whole
              # cycle (acquired before the sync transaction, released after
              # the post-commit steps), and the probe samples every
              # millisecond while this fiber blocks on the cycle's own
              # database statements — the window cannot be missed.
              held_seen = Channel(Bool).new(1)
              spawn do
                seen = false
                500.times do
                  if ddl_gate_lock_count(probe_conn, session: false) > 0
                    seen = true
                    break
                  end
                  sleep 1.millisecond
                end
                held_seen.send(seen)
              end

              # Two ticks: the first observes the fingerprint (the debounce),
              # the second cycles the child and runs the gated sync
              # transaction.
              watcher.sync_now
              watcher.sync_now

              held_seen.receive.should be_true

              # No grant of the gate key remains anywhere — the session
              # wrap released on every connection, including the cycle's.
              ddl_gate_lock_count(probe_conn, session: false).should eq(0)
            ensure
              probe_conn.close
              probe.close
            end
          end
        end
      end
    end

    describe "change detection" do
      it "does not re-cycle an unchanged child" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            before = watcher_mutations(db, "core", "DocType", "aorders.Widget")
            watcher_polls(watcher, 3)
            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(before)
          end
        end
      end

      it "debounces a change until the fingerprint is stable on two consecutive polls" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            before = watcher_mutations(db, "core", "DocType", "aorders.Widget")
            watcher_touch_file(File.join(a_path, "domain.yml"),
              "content:\n  description: \"edited\"\n  color: \"#654321\"\n")

            watcher.sync_now
            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(before)

            watcher.sync_now
            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(before + 1)
          end
        end
      end

      it "detects same-mtime content changes in a file larger than the hash buffer" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")
            domain_file = File.join(a_path, "domain.yml")
            original = File.read(domain_file)
            large = original + "\n# " + ("x" * (128 * 1024)) + "chunk-marker-a\n"
            File.write(domain_file, large)
            mtime = File.info(domain_file).modification_time
            watcher = watcher_build(root)
            watcher_polls(watcher)
            before = watcher_mutations(db, "core", "DocType", "aorders.Widget")

            changed = large.sub("chunk-marker-a", "chunk-marker-b")
            File.write(domain_file, changed)
            File.utime(mtime, mtime, domain_file)
            watcher_polls(watcher)

            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(before + 1)
          end
        end
      end

      it "syncs only the changed child; sibling domains do not cycle" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_seed_domain(db, "bcrm")
            a_path = watcher_write_bundle(db, "aorders", root)
            watcher_write_bundle(db, "bcrm", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")
            Facet::Domain::Scratch.dispose!(db, "bcrm")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            before_a = watcher_mutations(db, "core", "DocType", "aorders.Widget")
            before_b = watcher_mutations(db, "core", "DocType", "bcrm.Widget")

            watcher_touch_file(File.join(a_path, "domain.yml"),
              "content:\n  description: \"edited\"\n  color: \"#654321\"\n")
            watcher_polls(watcher)

            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(before_a + 1)
            watcher_mutations(db, "core", "DocType", "bcrm.Widget").should eq(before_b)
          end
        end
      end

      it "keeps a failing child's previous state and does not block its sibling's cycle" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_seed_domain(db, "bcrm")
            a_path = watcher_write_bundle(db, "aorders", root)
            b_path = watcher_write_bundle(db, "bcrm", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")
            Facet::Domain::Scratch.dispose!(db, "bcrm")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # Break sibling B's bundle: the entry file the reader requires
            # is gone, so `Archive.read` fails for THIS child only.
            File.delete(File.join(b_path, "domain.yml"))

            before_a = watcher_mutations(db, "core", "DocType", "aorders.Widget")
            watcher_touch_file(File.join(a_path, "domain.yml"),
              "content:\n  description: \"edited\"\n  color: \"#654321\"\n")
            watcher_polls(watcher)

            # A cycled despite B's failure.
            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(before_a + 1)
            # B kept its last synced state.
            watcher_live?(db, "core", "Domain", "bcrm").should be_true
            watcher_live?(db, "core", "DocType", "bcrm.Widget").should be_true
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("could not read bundle for 'bcrm'")) }.should be_true
          end
        end
      end
    end

    describe "duplicate source_domain" do
      it "syncs only the alphabetically first child and warns every cycle" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "dupe")
            first_path = watcher_write_bundle(db, "dupe", root)
            second_path = File.join(root, "zzz_late")
            FileUtils.cp_r(first_path, second_path)
            Facet::Domain::Scratch.dispose!(db, "dupe")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # One seed mutation (the domain was live before the watcher
            # existed) plus one import cycle wrote the doctype, despite two
            # changed children — the loser child never cycles.
            watcher_mutations(db, "core", "DocType", "dupe.Widget").should eq(2)
            watcher_live?(db, "core", "DocType", "dupe.Widget").should be_true

            # A change in the loser child never cycles.
            watcher_touch_file(File.join(second_path, "domain.yml"),
              "content:\n  description: \"edited\"\n  color: \"#654321\"\n")
            watcher_polls(watcher)
            watcher_mutations(db, "core", "DocType", "dupe.Widget").should eq(2)

            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("duplicate source_domain 'dupe'")) }.should be_true
          end
        end
      end
    end

    describe "documents mode: preserve" do
      it "keeps documents created through the app across a definition rebuild" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            watcher_create_doc(db, "aorders", "Widget", "app1", %({"name": "app-made"}))
            watcher_touch_file(File.join(a_path, "domain.yml"),
              "content:\n  description: \"edited\"\n  color: \"#654321\"\n")
            watcher_polls(watcher)

            watcher_live?(db, "aorders", "Widget", "app1").should be_true
            watcher_live?(db, "aorders", "Widget", "seed1").should be_true
          end
        end
      end

      it "replays bundle documents into gaps only (idempotent skip of existing rows)" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # A new document file lands in the bundle: the next cycle
            # creates the missing row.
            doc_dir = File.join(a_path, "documents", "aorders.Widget")
            Dir.mkdir_p(doc_dir)
            watcher_touch_file(File.join(doc_dir, "new1.yml"),
              "content:\n  name: \"from bundle\"\nmeta: {}\n")
            watcher_polls(watcher)

            watcher_live?(db, "aorders", "Widget", "new1").should be_true
            watcher_mutations(db, "aorders", "Widget", "new1").should eq(1)

            # Another cycle skips the existing row — no second create.
            watcher_polls(watcher)
            watcher_mutations(db, "aorders", "Widget", "new1").should eq(1)
          end
        end
      end

      it "discards the documents of a doctype that leaves the bundle and warns for structurally changed survivors" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders", doctypes: ["Widget", "Extra"])
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            watcher_create_doc(db, "aorders", "Extra", "extra1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            watcher_create_doc(db, "aorders", "Widget", "app1", %({"name": "app-made"}))

            # Extra's definition file is deleted; Widget's fields change
            # structurally (name → other) while carrying live documents. The
            # change carries a version bump so the merge gate accepts it; the
            # search template names `display_name` because the `name` field
            # it used to read is gone.
            File.delete(File.join(a_path, "doctypes", "aorders.Extra.yml"))
            watcher_touch_file(File.join(a_path, "doctypes", "aorders.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: aorders\n  schema_version: 2\n  search: \"{{ display_name }}\"\n  fields:\n    other:\n      type: string\nmeta:\n  parent_id: aorders\n")
            watcher_polls(watcher)

            # The removed doctype's data is discarded with it.
            watcher_live?(db, "aorders", "Extra", "extra1").should be_false
            watcher_live?(db, "core", "DocType", "aorders.Extra").should be_false
            # The surviving doctype's documents are kept.
            watcher_live?(db, "aorders", "Widget", "app1").should be_true
            watcher_live?(db, "aorders", "Widget", "seed1").should be_true
            # The structure change warned.
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("aorders.Widget' changed structure")) }.should be_true
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("stale derived columns possible")) }.should be_true
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("aorders.Extra' left the bundle")) }.should be_true
          end
        end
      end
    end

    describe "documents mode: discard" do
      it "discards app-created documents and reseeds the bundle every cycle" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root, Facet::Config::DocumentsMode::Discard)
            watcher_polls(watcher)

            watcher_create_doc(db, "aorders", "Widget", "app1", %({"name": "app-made"}))
            watcher_touch_file(File.join(a_path, "domain.yml"),
              "content:\n  description: \"edited\"\n  color: \"#654321\"\n")
            watcher_polls(watcher)

            # The app-created document is gone; the bundle's own row is
            # reseeded from scratch. Three create mutations: the seed, the
            # first import, and the rebuild after the edit.
            watcher_live?(db, "aorders", "Widget", "app1").should be_false
            watcher_live?(db, "aorders", "Widget", "seed1").should be_true
            watcher_mutations(db, "aorders", "Widget", "seed1").should eq(3)
          end
        end
      end
    end

    describe "replace and removal policy" do
      it "warns once when replacing a domain this process did not create" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            # The domain exists before the watcher ever saw it.
            watcher_seed_domain(db, "aorders")
            watcher_write_bundle(db, "aorders", root)

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # The pre-existing domain was replaced, not duplicated.
            watcher_live?(db, "core", "Domain", "aorders").should be_true
            watcher_mutations(db, "core", "DocType", "aorders.Widget").should eq(2)
            WATCHER_LOGS.count { |e| e.message.try(&.includes?("was not created by this watcher")) }.should eq(1)
          end
        end
      end

      it "keeps a removed bundle's domain and warns once per removal" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "bcrm")
            b_path = watcher_write_bundle(db, "bcrm", root)
            Facet::Domain::Scratch.dispose!(db, "bcrm")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            FileUtils.rm_r(b_path)
            watcher.sync_now

            # The last synced state is kept — nothing deletes a live domain.
            watcher_live?(db, "core", "Domain", "bcrm").should be_true
            watcher_live?(db, "core", "DocType", "bcrm.Widget").should be_true
            WATCHER_LOGS.count { |e| e.message.try(&.includes?("'#{b_path}' was removed")) }.should eq(1)

            # Further polls do not repeat the warning.
            watcher.sync_now
            WATCHER_LOGS.count { |e| e.message.try(&.includes?("'#{b_path}' was removed")) }.should eq(1)
          end
        end
      end
    end

    describe "event flush" do
      it "flushes the pending event queue after a successful cycle" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher.sync_now
            # The import enqueued events on this fibre; the second tick
            # (the cycle) must have flushed them.
            watcher.sync_now
            Facet::Event::Publisher.pending_count.should eq(0)
          end
        end
      end
    end

    describe "grant self-acceptance" do
      it "activates the ticket the synced domain's replicate edge files" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            producer = "gprod-#{unique_suffix}"
            consumer = "guse-#{unique_suffix}"

            # Producer: a plain doctype with a `name` field (the source).
            watcher_seed_edge_domain(db, producer, "Thing", %({"name": {"type": "string"}}))
            # Consumer: a doctype whose replica pulls Thing.name — the
            # cross-domain edge the import files a ticket for.
            watcher_seed_edge_domain(db, consumer, "Haul", %({
              "ref": {"type": "reference", "doctype": "#{producer}.Thing"},
              "ref_name": {"type": "string", "replicate": {"via": "ref", "field": "name"}}
            }), search_field: "ref_name")
            watcher_write_bundle(db, producer, root)
            watcher_write_bundle(db, consumer, root)
            Facet::Domain::Scratch.dispose!(db, producer)
            Facet::Domain::Scratch.dispose!(db, consumer)

            watcher = watcher_build(root)
            watcher.sync_now
            watcher.sync_now

            # The import filed the ticket inactive (system actor) and the
            # same cycle's self-acceptance pass activated it — the dev loop
            # never stalls on a manual activation.
            grant = watcher_grant_for(db, producer, consumer)
            grant.should_not be_nil
            grant.not_nil!.as_h["active"].as_bool.should be_true

            # The activation queued the mirror-row backfill (QB-07).
            rows = db.query_all(
              "SELECT status FROM background_jobs WHERE kind = 'replication_backfill' " \
              "AND payload->>'domain' = $1 AND payload->>'doc_type' = 'Haul'",
              consumer, as: String)
            rows.should eq(["pending"])

            # Idempotent: a re-sync of the same bundle touches nothing —
            # the grant keeps one create (filing) and one update
            # (activation) in the mutation log.
            grant_id = db.query_one(
              "SELECT id FROM projections WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
              "AND deleted_at IS NULL AND meta->>'parent_id' = $1 " \
              "AND content->>'consumer_domain' IN ($2, 'core.Domain.' || $2)",
              producer, consumer, as: String)
            watcher_touch_file(File.join(root, consumer, "bundle.yml"), File.read(File.join(root, consumer, "bundle.yml")) + "\n")
            watcher.sync_now
            watcher.sync_now

            watcher_grant_for(db, producer, consumer).not_nil!.as_h["active"].as_bool.should be_true
            updates = db.query_one(
              "SELECT count(*) FROM mutations WHERE domain = 'core' AND doc_type = 'DomainGrant' " \
              "AND doc_id = $1 AND action = 'update'",
              grant_id, as: Int64)
            updates.should eq(1)
          end
        end
      end
    end

    describe "post-sync diagnostics" do
      it "logs a check summary after a cycle with a known reference issue" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            # Rewrite the doctype file so the bundle carries a reference
            # field whose target is not a registered doctype — authoring
            # time does not enforce cross-doctype targets, so the import
            # succeeds and `Doctype::Check` reports the reference warning.
            watcher_touch_file(File.join(a_path, "doctypes", "aorders.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: aorders\n  schema_version: 1\n  aggregate_root: true\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\n    owner:\n      doctype: aorders.Missing\nmeta:\n  parent_id: aorders\n")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            watcher_live?(db, "core", "DocType", "aorders.Widget").should be_true
            # The reference issue counts, plus the missing display_name
            # :info notice (`check_defaults`). The 5 missing standard view
            # kinds (view, form, quickView, inline, card) are `:info`
            # notices and do not join the issue count.
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("check for 'aorders': 1 issue(s)")) }.should be_true
            # The summary line carries only the first message; the full
            # report records the reference issue.
            report = Facet::Dev::CheckReport.fetch("aorders")
            report.should_not be_nil
            report.not_nil!.as(Facet::Dev::CheckReport::Report).doctypes.flat_map(&.issues.map(&.message))
              .any?(&.includes?("Reference field 'owner' targets doctype 'aorders.Missing'")).should be_true
          end
        end
      end

      it "reprojects a structurally changed doctype with preserved documents and skips unchanged ones" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders", doctypes: ["Widget", "Extra"])
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            watcher_create_doc(db, "aorders", "Extra", "extra1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # Widget's structure changes while carrying a live document;
            # Extra stays as authored. The kept row's derived columns are
            # re-projected; the untouched doctype's row is not touched. The
            # edit carries a version bump so the merge gate accepts the
            # field change, and the search template names `display_name`
            # because the `name` field it read is gone.
            watcher_touch_file(File.join(a_path, "doctypes", "aorders.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: aorders\n  schema_version: 2\n  search: \"{{ display_name }}\"\n  fields:\n    other:\n      type: string\nmeta:\n  parent_id: aorders\n")
            watcher_polls(watcher)

            # The re-project is projection maintenance: no mutation row
            # lands on the document. The kept row's derived columns are
            # rewritten in place — search now renders `display_name`, which
            # this doctype does not define, so the corpus goes NULL. The
            # untouched doctype's row keeps its corpus, and only the
            # re-projected definition row carries the per-run snapshot
            # touch.
            watcher_search_for(db, "seed1").should be_nil
            watcher_search_for(db, "extra1").should eq("seeded")
            watcher_reproject_touches(db, "aorders.Widget").should eq(1)
            watcher_reproject_touches(db, "aorders.Extra").should eq(0)
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("reprojected 'aorders.Widget'")) }.should be_true
          end
        end
      end

      it "reprojects a search-template edit with preserved documents (the pre-sync gap)" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # Only the derived surface changes: the `search` template. The
            # fields are untouched, yet the kept rows' search column is
            # now stale — this edit must warn and re-project. The seed
            # already declares `{{ name }}`, so the edit widens the corpus.
            watcher_touch_file(File.join(a_path, "doctypes", "aorders.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: aorders\n  schema_version: 1\n  fields:\n    name:\n      type: string\n  search: \"{{ name }} {{ name }}\"\nmeta:\n  parent_id: aorders\n")
            watcher_polls(watcher)

            # The re-project rewrites the corpus in place — the doubled
            # template renders `seeded seeded` — and no mutation row lands
            # on the document; the definition row carries the per-run touch.
            watcher_search_for(db, "seed1").should eq("seeded seeded")
            watcher_reproject_touches(db, "aorders.Widget").should eq(1)
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("aorders.Widget' changed structure or derived surface")) }.should be_true
            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("reprojected 'aorders.Widget'")) }.should be_true
          end
        end
      end

      it "stays silent on an actions-only edit" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # Runtime-only surface: stored documents never embed actions,
            # and no derived column depends on them.
            watcher_touch_file(File.join(a_path, "doctypes", "aorders.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: aorders\n  schema_version: 1\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\n  actions:\n    go: {}\nmeta:\n  parent_id: aorders\n")
            watcher_polls(watcher)

            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("changed structure")) }.should be_false
            watcher_search_for(db, "seed1").should eq("seeded")
            watcher_reproject_touches(db, "aorders.Widget").should eq(0)
          end
        end
      end

      it "stays silent on a member_of-only edit" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "aorders")
            watcher_create_doc(db, "aorders", "Widget", "seed1", %({"name": "seeded"}))
            a_path = watcher_write_bundle(db, "aorders", root)
            Facet::Domain::Scratch.dispose!(db, "aorders")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # Composition-only: no derived column depends on member_of.
            watcher_touch_file(File.join(a_path, "doctypes", "aorders.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: aorders\n  schema_version: 1\n  fields:\n    name:\n      type: string\n  member_of: Company\nmeta:\n  parent_id: aorders\n")
            watcher_polls(watcher)

            WATCHER_LOGS.any? { |e| e.message.try(&.includes?("changed structure")) }.should be_false
            watcher_search_for(db, "seed1").should eq("seeded")
            watcher_reproject_touches(db, "aorders.Widget").should eq(0)
          end
        end
      end
    end

    describe "import failure diagnostics (B-365)" do
      after_each do
        Facet::Dev::CheckReport.clear
      end

      it "records an import-failure marker and logs the formatted details when the import fails" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "afail")
            a_path = watcher_write_bundle(db, "afail", root)
            Facet::Domain::Scratch.dispose!(db, "afail")

            # A field name that fails identifier validation: the definition
            # parses, and the authoring gate's schema validation rejects it
            # with a structured detail — the fresh import returns a
            # `ServiceError` carrying that detail.
            watcher_touch_file(File.join(a_path, "doctypes", "afail.Widget.yml"),
              "content:\n  doctype: Widget\n  domain: afail\n  schema_version: 1\n  aggregate_root: true\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\n    Bad-Name:\n      type: string\nmeta:\n  parent_id: afail\n")

            watcher = watcher_build(root)
            watcher_polls(watcher)

            # The import rolled back: the domain stays absent. The failure
            # is still visible as the stored marker.
            watcher_live?(db, "core", "Domain", "afail").should be_false
            failure = Facet::Dev::CheckReport.fetch("afail").as(Facet::Dev::CheckReport::ImportFailure)
            failure.status.should eq(422)
            failure.message.should contain("afail.Widget: schema validation failed")
            failure.doctypes.should eq(["afail.Widget"])
            failure.details.any? { |d| d.field == "Bad-Name" && d.message.includes?("is not a valid identifier") }.should be_true

            # The log carries the CLI-formatted details block: the summary
            # line, then one indented line per structured detail.
            WATCHER_LOGS.any? do |e|
              message = e.message
              message.try(&.includes?("import for 'afail'")) &&
                message.try(&.includes?("keeping previous state")) &&
                message.try(&.includes?("\n  details:")) &&
                message.try(&.includes?("- Bad-Name: is not a valid identifier")) &&
                message.try(&.includes?("[schema]"))
            end.should be_true
          end
        end
      end

      it "overwrites the import-failure marker with the check report when a later cycle imports the bundle" do
        with_watch_root do |root|
          Facet::Database.with_db do |db|
            watcher_reseed_core(db)
            watcher_seed_domain(db, "afail")
            a_path = watcher_write_bundle(db, "afail", root)
            Facet::Domain::Scratch.dispose!(db, "afail")

            broken = "content:\n  doctype: Widget\n  domain: afail\n  schema_version: 1\n  aggregate_root: true\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\n    Bad-Name:\n      type: string\nmeta:\n  parent_id: afail\n"
            fixed = "content:\n  doctype: Widget\n  domain: afail\n  schema_version: 1\n  aggregate_root: true\n  search: \"{{ name }}\"\n  fields:\n    name:\n      type: string\nmeta:\n  parent_id: afail\n"
            doctype_path = File.join(a_path, "doctypes", "afail.Widget.yml")

            watcher = watcher_build(root)

            watcher_touch_file(doctype_path, broken)
            watcher_polls(watcher)
            Facet::Dev::CheckReport.fetch("afail").as(Facet::Dev::CheckReport::ImportFailure)

            watcher_touch_file(doctype_path, fixed)
            watcher_polls(watcher)

            watcher_live?(db, "core", "Domain", "afail").should be_true
            report = Facet::Dev::CheckReport.fetch("afail").as(Facet::Dev::CheckReport::Report)
            report.domain.should eq("afail")
          end
        end
      end
    end

    describe "fibre lifecycle" do
      it "starts, runs, and stops the poll fibre" do
        with_watch_root do |root|
          watcher = watcher_build(root)
          watcher.running?.should be_false

          watcher.start
          watcher.running?.should be_true

          watcher.stop
          assert_eventually { !watcher.running? }
        end
      end
    end
  end

  describe "role templates in the sync cycle", tags: "db" do
    it "creates the bundled template in iam, stamped with the folder bundle's source_domain" do
      with_watch_root do |root|
        Facet::Database.with_db do |db|
          watcher_reseed_core(db)
          watcher_seed_domain(db, "wrt")
          a_path = watcher_write_bundle(db, "wrt", root)
          watcher_write_template(a_path, "sales_rep", "wrt.Widget")
          Facet::Domain::Scratch.dispose!(db, "wrt")

          watcher = watcher_build(root)
          watcher_polls(watcher)

          watcher_live?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep").should be_true
          row = watcher_template_row(db, "sales_rep").not_nil!
          row["source"]["package"].as_s.should eq("wrt")
          row["source"]["version"].as_s.should match(/\A[0-9a-f]{12}\z/)
          row["permissions"][0]["on"].as_s.should eq("wrt.Widget")
        end
      end
    end

    it "re-syncs an unchanged template as a no-op — no mutation spam on every poll" do
      with_watch_root do |root|
        Facet::Database.with_db do |db|
          watcher_reseed_core(db)
          watcher_seed_domain(db, "wrt")
          a_path = watcher_write_bundle(db, "wrt", root)
          watcher_write_template(a_path, "sales_rep", "wrt.Widget")
          Facet::Domain::Scratch.dispose!(db, "wrt")

          watcher = watcher_build(root)
          watcher_polls(watcher)
          before = db.query_one("SELECT count(*) FROM mutations WHERE domain = 'iam' AND doc_type = 'RoleTemplate' AND doc_id = 'iam.RoleTemplate.sales_rep'", as: Int64)

          watcher_polls(watcher, 3)
          db.query_one("SELECT count(*) FROM mutations WHERE domain = 'iam' AND doc_type = 'RoleTemplate' AND doc_id = 'iam.RoleTemplate.sales_rep'", as: Int64).should eq(before)
        end
      end
    end

    it "merges a template file edit and re-merges the composed roles in the same cycle" do
      with_watch_root do |root|
        Facet::Database.with_db do |db|
          watcher_reseed_core(db)
          watcher_seed_domain(db, "wrt")

          # The composed role follows the template before it lands; the
          # propagation on the merge cycle re-derives its rights.
          Facet::Mutation::Client.create(
            db, "iam", "Roles",
            doc_id: "iam.Roles.closer",
            content: %({"name": "closer", "level": 20, "template_refs": ["sales_rep"], "permissions": []}),
            actioner_id: "system:test",
          )

          a_path = watcher_write_bundle(db, "wrt", root)
          watcher_write_template(a_path, "sales_rep", "wrt.Widget")
          Facet::Domain::Scratch.dispose!(db, "wrt")

          watcher = watcher_build(root)
          watcher_polls(watcher)
          watcher_live?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep").should be_true

          # The file edit: the line's action widens from read to update.
          watcher_write_template(a_path, "sales_rep", "wrt.Widget", action: "update")
          watcher_polls(watcher)

          row = watcher_template_row(db, "sales_rep").not_nil!
          row["permissions"][0]["action"].as_s.should eq("update")

          role = Facet::Mutation::Client.fetch_content(db, "iam", "Roles", "iam.Roles.closer")
          role["permissions"][0]["action"].as_s.should eq("update")
          role["permissions"][0]["on"].as_s.should eq("wrt.Widget")
          role_cause = db.query_one("SELECT cause_name FROM mutations WHERE domain = 'iam' AND doc_type = 'Roles' AND doc_id = 'iam.Roles.closer' ORDER BY idx DESC LIMIT 1", as: String)
          role_cause.should eq("role_template_propagation")
        end
      end
    end

    it "overrides a template hand-edited in the app — the folder is the authority" do
      with_watch_root do |root|
        Facet::Database.with_db do |db|
          watcher_reseed_core(db)
          watcher_seed_domain(db, "wrt")
          a_path = watcher_write_bundle(db, "wrt", root)
          watcher_write_template(a_path, "sales_rep", "wrt.Widget")
          Facet::Domain::Scratch.dispose!(db, "wrt")

          watcher = watcher_build(root)
          watcher_polls(watcher)

          # Hand-edit in the app: the stored content drifts from the
          # last import's version hash.
          stored = watcher_template_row(db, "sales_rep").not_nil!
          edited = stored.as_h.dup
          edited["description"] = JSON::Any.new("hand edit")
          diff = Facet::Mutation::JsonDiff.diff(stored, JSON::Any.new(edited))
          Facet::Mutation::Client.update(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep",
            diff_json: diff.to_json, actioner_id: "system:test")

          # Any file change cycles the child; the sync then merges the
          # folder content over the hand edit.
          watcher_touch_file(File.join(a_path, "domain.yml"),
            "content:\n  description: \"edited\"\n  color: \"#654321\"\n")
          watcher_polls(watcher)

          row = watcher_template_row(db, "sales_rep").not_nil!
          row["description"].as_s.should eq("template sales_rep")
        end
      end
    end

    it "keeps a template removed from the bundle (never delete)" do
      with_watch_root do |root|
        Facet::Database.with_db do |db|
          watcher_reseed_core(db)
          watcher_seed_domain(db, "wrt")
          a_path = watcher_write_bundle(db, "wrt", root)
          watcher_write_template(a_path, "sales_rep", "wrt.Widget")
          Facet::Domain::Scratch.dispose!(db, "wrt")

          watcher = watcher_build(root)
          watcher_polls(watcher)
          watcher_live?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep").should be_true

          File.delete(File.join(a_path, "role_templates", "sales_rep.yml"))
          watcher_polls(watcher)

          watcher_live?(db, "iam", "RoleTemplate", "iam.RoleTemplate.sales_rep").should be_true
        end
      end
    end
  end

  describe Config do
    describe "dev.domain_watch" do
      it "is nil when the dev section is absent" do
        cfg = Config.from_yaml_node(watcher_config_yaml)
        cfg.dev.domain_watch.should be_nil
      end

      it "loads path, poll_ms, and the preserve default" do
        with_watch_root do |root|
          cfg = Config.from_yaml_node(watcher_config_yaml(
            <<-YAML
              dev:
                domain_watch:
                  path: #{root}
              YAML
          ))
          watch = cfg.dev.domain_watch
          watch.should_not be_nil
          watch = watch.as(Config::DomainWatchConfig)
          watch.path.should eq(root)
          watch.poll_ms.should eq(500)
          watch.documents.should eq(Config::DocumentsMode::Preserve)
        end
      end

      it "loads the discard documents mode" do
        with_watch_root do |root|
          cfg = Config.from_yaml_node(watcher_config_yaml(
            <<-YAML
              dev:
                domain_watch:
                  path: #{root}
                  poll_ms: 250
                  documents: discard
              YAML
          ))
          watch = cfg.dev.domain_watch
          watch.should_not be_nil
          watch = watch.as(Config::DomainWatchConfig)
          watch.poll_ms.should eq(250)
          watch.documents.should eq(Config::DocumentsMode::Discard)
        end
      end

      it "raises on an unknown documents value" do
        with_watch_root do |root|
          expect_raises(ArgumentError, /documents/) do
            Config.from_yaml_node(watcher_config_yaml(
              <<-YAML
                dev:
                  domain_watch:
                    path: #{root}
                    documents: sometimes
                YAML
            ))
          end
        end
      end

      it "raises on a poll_ms below the lower bound" do
        with_watch_root do |root|
          expect_raises(ArgumentError, /poll_ms/) do
            Config.from_yaml_node(watcher_config_yaml(
              <<-YAML
                dev:
                  domain_watch:
                    path: #{root}
                    poll_ms: 50
                YAML
            ))
          end
        end
      end

      it "raises on a missing path" do
        expect_raises(ArgumentError, /path is required/) do
          Config.from_yaml_node(watcher_config_yaml(
            <<-YAML
              dev:
                domain_watch:
                  poll_ms: 500
              YAML
          ))
        end
      end

      it "raises on a path that is not a readable directory" do
        expect_raises(ArgumentError, /not a readable directory/) do
          Config.from_yaml_node(watcher_config_yaml(
            <<-YAML
              dev:
                domain_watch:
                  path: /nonexistent/facet-watch-root-#{unique_suffix}
              YAML
          ))
        end
      end
    end
  end
end
