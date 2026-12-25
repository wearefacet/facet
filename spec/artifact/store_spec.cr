# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/artifact/store"

private def store_cursor_artifact(db, id : String, sha : String, created_at : Time) : Nil
  db.exec(
    "INSERT INTO artifacts (id, filename, mime_type, size, signature_sha256, path, created_at) " \
    "VALUES ($1, 'cursor.bin', 'application/octet-stream', 1, $2, $3, $4)",
    id, sha, "#{sha}/#{id}", created_at,
  )
end

private def store_cursor_owner(db, artifact_id : String, id : String, created_at : Time) : Nil
  db.exec(
    "INSERT INTO artifact_owners (id, artifact_id, domain, doc_type, doc_id, field_path, created_by, created_at) " \
    "VALUES ($1, $2, 'cursor', 'Asset', $3, 'file', 'system', $4)",
    id, artifact_id, "doc-#{id}", created_at,
  )
end

describe Facet::Artifact::Store, tags: "db" do
  before_each do
    with_db &.exec("TRUNCATE artifact_references, artifact_grants, artifact_owners, artifacts RESTART IDENTITY CASCADE")
  end

  it "stops a candidate walk at the first match and crosses page boundaries" do
    with_db do |db|
      sha = "cursor-sha"
      ids = Array.new(Facet::Artifact::Store::CANDIDATE_PAGE_SIZE + 2) do |i|
        id = "candidate-#{i.to_s.rjust(4, '0')}"
        store_cursor_artifact(db, id, sha, Time.utc + i.milliseconds)
        id
      end

      visited = [] of String
      selected = Facet::Artifact::Store.find_candidate_by_sha256(db, sha) do |candidate|
        visited << candidate.id
        candidate.id == ids.last
      end
      selected.not_nil!.id.should eq(ids.last)
      visited.should eq(ids)

      visited.clear
      selected = Facet::Artifact::Store.find_candidate_by_sha256(db, sha) do |candidate|
        visited << candidate.id
        true
      end
      selected.not_nil!.id.should eq(ids.first)
      visited.should eq([ids.first])
    end
  end

  it "stops an owner walk at the first match and crosses page boundaries" do
    with_db do |db|
      artifact_id = "cursor-artifact"
      store_cursor_artifact(db, artifact_id, "owner-sha", Time.utc)
      ids = Array.new(Facet::Artifact::Store::OWNER_PAGE_SIZE + 2) do |i|
        id = "owner-#{i.to_s.rjust(4, '0')}"
        store_cursor_owner(db, artifact_id, id, Time.utc)
        id
      end

      visited = [] of String
      selected = Facet::Artifact::Store.find_owner_row_matching(db, artifact_id) do |owner|
        visited << owner.id
        owner.id == ids.last
      end
      selected.not_nil!.id.should eq(ids.last)
      visited.should eq(ids)

      visited.clear
      selected = Facet::Artifact::Store.find_owner_row_matching(db, artifact_id) do |owner|
        visited << owner.id
        true
      end
      selected.not_nil!.id.should eq(ids.first)
      visited.should eq([ids.first])
    end
  end
end
