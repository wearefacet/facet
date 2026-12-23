# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype/reproject"

# Specs for `Facet::Doctype::Reproject`.
#
# Each spec creates a doctype with a `search` definition and a few documents,
# then poisons the `projections.search` column via a direct UPDATE (bypassing
# the mutation trigger) to simulate the stale-derived-column drift the
# service is designed to fix. After `Reproject.call`, the search column must
# be recomputed from the doctype's `search:` paths. The re-projection is
# projection maintenance, not a document mutation: no `mutations` row lands
# for the documents, and `state` / `updated_at` / `last_updated_by` keep
# describing the last real mutation. One snapshot mutation per run lands on
# the `core.DocType` definition row — the per-run ETag rotation.

# Creates a doctype with a `search` template and *count* documents,
# then poisons every row's `projections.search` column with the sentinel
# "POISONED" so re-projection is detectable. Returns the document ids.
private def setup_doctype_with_poisoned_search(db, domain, doctype, count) : Array(String)
  ensure_domain(db, domain)
  create_schema = %({
    "doctype": "#{doctype}", "domain": "#{domain}",
    "display_name": "{{ name }}",
    "search": "{{ name }} {{ domain_name }}",
    "fields": {
      "name": {"type": "string"},
      "domain_name": {"type": "string"}
    }
  })
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

  ids = [] of String
  count.times do |i|
    r = Facet::Document::Create.call(
      db, domain, doctype,
      %({"name": "Acme Corp #{i}", "domain_name": "acme#{i}.example.com"}),
      Facet::RBAC::AuthContext.system
    )
    expect_create_success(r)
    ids << r.as(Facet::Document::Create::Result).projection.id
  end

  # Poison every row's search column directly. This mimics the drift
  # Reproject fixes: content is correct, but the derived `search` column
  # carries stale fallback data.
  db.exec(
    "UPDATE projections SET search = 'POISONED' WHERE domain = $1 AND doc_type = $2",
    domain, doctype
  )
  ids
end

# Reads the search column of a single projection row.
private def search_for(db, id) : String?
  db.query_one("SELECT search FROM projections WHERE id = $1", id, as: String?)
end

# Reads the display_name column of a single projection row.
private def display_name_for(db, id) : String?
  db.query_one("SELECT display_name FROM projections WHERE id = $1", id, as: String?)
end

# Reads the links column of a single projection row (JSON text).
private def links_for(db, id) : String
  db.query_one("SELECT links::text FROM projections WHERE id = $1", id, as: String)
end

# Reads one row's optimistic-lock token and wall-clock stamp.
private def state_and_updated_at_for(db, id) : {String, Time}
  db.query_one("SELECT state, updated_at FROM projections WHERE id = $1", id, as: {String, Time})
end

# Counts the mutations recorded for one doctype — the dry-run read path must
# not add any, and neither must the re-projection itself.
private def mutation_count(db, domain, doctype) : Int64
  db.query_one(
    "SELECT count(*) FROM mutations WHERE domain = $1 AND doc_type = $2",
    domain, doctype, as: Int64
  )
end

# The definition row's `state` (the ULID of the last mutation on the
# `core.DocType` document) and the count of mutations recorded for it.
private def definition_row(db, qualified) : {String, Int64}
  db.query_one(
    <<-SQL,
      SELECT p.state,
             (SELECT count(*) FROM mutations m
              WHERE m.domain = 'core' AND m.doc_type = 'DocType' AND m.doc_id = p.id)
      FROM projections p
      WHERE p.domain = 'core' AND p.doc_type = 'DocType' AND p.id = $1
    SQL
    qualified, as: {String, Int64}
  )
end

module Facet::Doctype::Reproject
  describe Reproject, tags: "db" do
    it "writes no mutation rows and leaves state and updated_at untouched" do
      with_temp_doctype("reprojectnomut") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)
        mutations_before = mutation_count(db, domain, doctype)
        before = ids.map { |id| state_and_updated_at_for(db, id) }

        result = Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }
        result.as(Reproject::Result).stats.processed.get.should eq(2)

        # The corpus converged without a single history row: the document
        # did not change, only its derived columns.
        mutation_count(db, domain, doctype).should eq(mutations_before)
        ids.each_with_index do |id, i|
          state_and_updated_at_for(db, id).should eq(before[i])
        end
      end
    end

    it "recomputes the display_name and links columns alongside search" do
      with_temp_doctype("reprojectcols") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)

        # Poison the other two derived columns the same way.
        db.exec(
          "UPDATE projections SET display_name = 'POISONED', links = '[\"urn:facet:x.Y.1\"]' " \
          "WHERE domain = $1 AND doc_type = $2",
          domain, doctype
        )

        Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }

        ids.each_with_index do |id, i|
          display_name_for(db, id).should eq("Acme Corp #{i}")
          # No reference or longtext fields on this doctype — the link set
          # is empty, and the poison is gone.
          links_for(db, id).should eq("[]")
        end
      end
    end

    it "touches the definition row once per run (the ETag rotation)" do
      with_temp_doctype("reprojecttouch") do |db, domain, doctype|
        setup_doctype_with_poisoned_search(db, domain, doctype, 2)
        qualified = "#{domain}.#{doctype}"
        def_state_before, def_muts_before = definition_row(db, qualified)

        result = Reproject.call(db, qualified, workers: 1, channel_cap: 4) { |_| }
        result.as(Reproject::Result).stats.processed.get.should eq(2)

        # Exactly one snapshot mutation on the definition document, and the
        # row's state moved — that is what rotates every client ETag.
        def_state_after, def_muts_after = definition_row(db, qualified)
        def_state_after.should_not eq(def_state_before)
        def_muts_after.should eq(def_muts_before + 1)
      end
    end

    it "aborts at start when the pinned definition state is stale" do
      with_temp_doctype("reprojectstale") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)
        qualified = "#{domain}.#{doctype}"
        def_state_before, def_muts_before = definition_row(db, qualified)

        result = Reproject.call(db, qualified, workers: 1, channel_cap: 4,
          expected_definition_state: "stale-enqueue-state") { |_| }
        res = result.as(Reproject::Result)
        res.aborted.should be_true
        res.stats.processed.get.should eq(0)

        # Nothing written: the poison survives and no touch lands.
        ids.each { |id| search_for(db, id).should eq("POISONED") }
        def_state_after, def_muts_after = definition_row(db, qualified)
        def_state_after.should eq(def_state_before)
        def_muts_after.should eq(def_muts_before)
      end
    end

    it "stops mid-run when a newer run owns the cancel key", tags: "redis" do
      with_temp_doctype("reprojectcancel") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)
        qualified = "#{domain}.#{doctype}"

        # A newer run signalled the doctype's cancel key; this run's id
        # no longer owns it.
        Facet::Doctype::ReprojectCancel.signal(qualified, "newer-run")

        result = Reproject.call(db, qualified, workers: 1, channel_cap: 4, run_id: "older-run") { |_| }
        res = result.as(Reproject::Result)
        res.aborted.should be_true
        res.stats.processed.get.should eq(0)
        ids.each { |id| search_for(db, id).should eq("POISONED") }

        with_redis do |r|
          r.del(Facet::Doctype::ReprojectCancel.key(qualified))
        end
      end
    end

    it "runs to completion when the run owns the cancel key", tags: "redis" do
      with_temp_doctype("reprojectown") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)
        qualified = "#{domain}.#{doctype}"

        # The enqueue pattern: signal first with THIS run's id — the run
        # must not cancel itself.
        Facet::Doctype::ReprojectCancel.signal(qualified, "my-run")

        result = Reproject.call(db, qualified, workers: 1, channel_cap: 4, run_id: "my-run") { |_| }
        result.as(Reproject::Result).stats.processed.get.should eq(2)
        ids.each_with_index do |id, i|
          search_for(db, id).should eq("acme corp #{i} acme#{i}.example.com")
        end

        with_redis do |r|
          r.del(Facet::Doctype::ReprojectCancel.key(qualified))
        end
      end
    end

    it "re-projects the search column from the doctype's `search:` template" do
      with_temp_doctype("reprojecthappy") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 3)

        # Sanity: poison landed.
        ids.each { |id| search_for(db, id).should eq("POISONED") }

        # Run with workers=1 to keep the test deterministic against the spec
        # pool (which is sized for the single test fiber, not a parallel pool).
        result = Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }
        res = result.as(Reproject::Result)
        res.stats.processed.get.should eq(3)
        res.stats.superseded.get.should eq(0)
        res.stats.skipped.get.should eq(0)
        res.stats.failed.get.should eq(0)

        # Each row's search column now equals the folded corpus of `name` and
        # `domain_name` (space-joined by the trigger). The sentinel is gone.
        ids.each_with_index do |id, i|
          search_for(db, id).should eq("acme corp #{i} acme#{i}.example.com")
        end
      end
    end

    it "leaves the content column byte-identical (content-preserving)" do
      with_temp_doctype("reprojectcontent") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)

        before_content = ids.map do |id|
          db.query_one("SELECT content FROM projections WHERE id = $1", id, as: JSON::Any)
        end

        Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }

        ids.each_with_index do |id, i|
          after = db.query_one("SELECT content FROM projections WHERE id = $1", id, as: JSON::Any)
          after.to_json.should eq(before_content[i].to_json)
        end
      end
    end

    it "is idempotent — running twice produces identical search state" do
      with_temp_doctype("reprojectidem") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)

        Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }
        search_after_first = ids.map { |id| search_for(db, id) }

        Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }
        ids.each_with_index do |id, i|
          search_for(db, id).should eq(search_after_first[i])
        end
      end
    end

    it "skips rows marked with meta.migration_error" do
      with_temp_doctype("reprojectskip") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)

        # Mark the first row as having a migration error.
        target_id = ids[0]
        db.exec(
          "UPDATE projections SET meta = jsonb_set(meta, '{migration_error}', '\"blocked\"') WHERE id = $1",
          target_id
        )

        result = Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) { |_| }
        res = result.as(Reproject::Result)
        res.stats.processed.get.should eq(1)
        res.stats.skipped.get.should eq(1)

        # The marked row is NOT re-projected — the sentinel survives.
        search_for(db, target_id).should eq("POISONED")

        # The unmarked row WAS re-projected.
        search_for(db, ids[1]).should eq("acme corp 1 acme1.example.com")
      end
    end

    it "skips tombstoned rows" do
      with_temp_doctype("reprojecttomb") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)

        # Tombstone the first row via the delete service so a proper `delete`
        # mutation lands (the tombstone keeps its search corpus per the
        # retention contract).
        del = Facet::Document::Delete.call(db, domain, doctype, ids[0], Facet::RBAC::AuthContext.system)
        del.should be_a(Facet::Document::Delete::Result)

        result = Reproject.call(db, "#{domain}.#{doctype}", workers: 1, channel_cap: 4) do |_|
        end
        res = result.as(Reproject::Result)
        # The producer's cursor filters `deleted_at IS NULL`, so the tombstone
        # is never enqueued — it is omitted, not superseded. Only the live row
        # is processed.
        res.stats.processed.get.should eq(1)
        res.stats.superseded.get.should eq(0)

        # The tombstone keeps its pre-delete search corpus (retention); the
        # reproject pass never touches it.
        search_for(db, ids[0]).should eq("POISONED")

        # The live row was re-projected.
        search_for(db, ids[1]).should eq("acme corp 1 acme1.example.com")
      end
    end

    it "returns ServiceError 404 when the doctype does not exist" do
      with_db do |db|
        result = Reproject.call(db, "nonexistent.Doctype", workers: 1) { |_| }
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(404)
      end
    end

    it "returns ServiceError 400 when the qualified doctype is malformed" do
      with_db do |db|
        result = Reproject.call(db, "noDotSeparator", workers: 1) { |_| }
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(400)
      end
    end

    # ── Count (the `--dry-run` read path) ─────────────────────────────────

    it "counts the live documents a run would re-project, and writes nothing" do
      with_temp_doctype("reprojectcount") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 3)
        mutations_before = mutation_count(db, domain, doctype)

        result = Reproject.count(db, "#{domain}.#{doctype}")
        result.as(Reproject::Count).total.should eq(3)

        # The read path must leave the corpus exactly as it found it: the
        # poisoned search survives and no snapshot mutation lands.
        ids.each { |id| search_for(db, id).should eq("POISONED") }
        mutation_count(db, domain, doctype).should eq(mutations_before)
      end
    end

    it "count excludes tombstones, matching what a run streams" do
      with_temp_doctype("reprojectcounttomb") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 2)
        del = Facet::Document::Delete.call(db, domain, doctype, ids[0], Facet::RBAC::AuthContext.system)
        del.should be_a(Facet::Document::Delete::Result)

        result = Reproject.count(db, "#{domain}.#{doctype}")
        result.as(Reproject::Count).total.should eq(1)
      end
    end

    it "count honours --limit so a dry run matches the capped run" do
      with_temp_doctype("reprojectcountlimit") do |db, domain, doctype|
        setup_doctype_with_poisoned_search(db, domain, doctype, 5)

        result = Reproject.count(db, "#{domain}.#{doctype}", limit: 2)
        result.as(Reproject::Count).total.should eq(2)
      end
    end

    it "count answers 404 for an unknown doctype and 400 for a malformed name" do
      with_db do |db|
        Reproject.count(db, "nonexistent.Doctype")
          .as(Facet::ServiceError).status.should eq(404)
        Reproject.count(db, "noDotSeparator")
          .as(Facet::ServiceError).status.should eq(400)
      end
    end

    it "processes keyset pages correctly with a small batch size" do
      with_temp_doctype("reprojectkeyset") do |db, domain, doctype|
        ids = setup_doctype_with_poisoned_search(db, domain, doctype, 5)

        # batch_size=2 forces the keyset cursor to advance through 3 pages.
        result = Reproject.call(db, "#{domain}.#{doctype}", batch_size: 2, workers: 1, channel_cap: 4) { |_| }
        res = result.as(Reproject::Result)
        res.stats.processed.get.should eq(5)

        # All rows re-projected — content still matches the expected search corpus.
        ids.each_with_index do |id, i|
          search_for(db, id).should eq("acme corp #{i} acme#{i}.example.com")
        end
      end
    end

    # The optimistic-lock supersede path (a `state` change between the
    # read and the guarded UPDATE) is structurally guaranteed by the
    # guard in the UPDATE's WHERE clause and is not exercised end-to-end
    # here — doing so reliably would need a custom channel that mutates
    # `state` between enqueue and worker acquire.
  end
end
