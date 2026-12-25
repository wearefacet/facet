# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "digest/sha256"
require "../database"
require "../util/script_helpers"
require "../artifact/uploader"
require "../artifact/store"
require "../jobs/handler"

module Facet
  module ImportExport
    # Bytes-only artifact writer for the import/export concern.
    #
    # An export result file (and, from the import stages, the staged input
    # file and the row manifest) has no owner document and no account
    # provenance: the bytes are consumed by their job, not held by a
    # projection row. The artifacts stay ownerless — no `artifact_owners`
    # row is written — and receive a durable `job_artifacts` marker in the
    # same transaction. The generic artifact gateway never serves them
    # (neither identity match nor the operator `download *.*` fallback can
    # bind a grant), and the marker survives pruning of the `background_jobs`
    # row. The job's own download route is the only retrieval path, and it
    # enforces the job's full caller provenance and current authorization.
    #
    # Retention is unchanged: with no owner rows these artifacts never
    # resolve against `projections`, so the prune eligibility query treats
    # them as before — the dangling-sweep `created_at` floor
    # (`artifact.prune_after_days`) is the retention window.
    #
    # Cleanup discipline mirrors `Artifact::Uploader.upload`: the shrine
    # put lands before the row insert (object storage cannot roll back),
    # and a failed insert deletes the object it put (best effort — the
    # `artifacts:reconcile` CLI sweeps misses).
    module Artifacts
      Log = ::Log.for("facet.import_export.artifacts")

      # The stored artifact. `path` is the shrine key; `size` the byte
      # count. `mime_type` goes on the row verbatim — the import/export
      # formats never arrive from a client, so no magic-byte sniff.
      record Put,
        artifact_id : String,
        path : String,
        size : Int64

      # Stores one byte stream as an ownerless `artifacts` row.
      #
      # The shrine put happens first; the `artifacts` row inserts inside
      # one short transaction, with no owner row. On any failure after the
      # put, the object is deleted and the error re-raised. The IO must
      # support `rewind` — the digest pass and the shrine put each read it
      # once (the export temp file and the import spooled upload both do).
      def self.put(
        db : DB::Connection,
        io : IO,
        filename : String,
        mime_type : String,
      ) : Put
        path_uploaded : String? = nil

        begin
          # Wire the shrine storage from the config before any put — the
          # same idempotent warm-up `Artifact::Uploader.upload` runs.
          Artifact::Uploader.configure_storages!

          artifact_id = Util::ScriptHelpers.ulid

          # One pass for the digest and the size, chunked — memory stays
          # flat whatever the file size.
          digest = Digest::SHA256.new
          buf = Bytes.new(65_536)
          size = 0_i64
          while (read = io.read(buf)) > 0
            digest.update(buf[0, read])
            size += read
          end
          sha256 = digest.hexfinal
          io.rewind

          path = "#{sha256}/#{artifact_id}"

          uploaded = Shrine.upload(io, Artifact::Uploader.primary_storage_key, location: path)
          path_uploaded = uploaded.id

          Database.with_transaction(db) do
            Artifact::Store.insert_artifact(
              db, artifact_id, filename, mime_type, size, sha256, path,
            )
            Artifact::Store.mark_job_artifact(db, artifact_id)
          end

          Put.new(artifact_id: artifact_id, path: path, size: size)
        rescue ex
          Artifact::Uploader.delete(path_uploaded) if path_uploaded
          raise ex
        end
      end

      # Spools one stored artifact to a fresh temp file and returns its
      # path. A missing or pruned artifact is a crash-class defect (the
      # grace window outlives the job's queue wait by far) and raises
      # `Jobs::JobError`. *label* names the consumed object in the error;
      # *prefix* names the temp file.
      def self.spool(
        db : DB::Connection,
        artifact_id : String,
        *,
        prefix : String,
        label : String,
      ) : String
        artifact = Artifact::Store.find_artifact(db, artifact_id)
        raise Jobs::JobError.new("#{label} artifact #{artifact_id} is gone") if artifact.nil? || artifact.deleted_at

        path = File.tempname(prefix)
        begin
          io = Artifact::Uploader.open(artifact.path)
          begin
            File.open(path, "wb") do |file|
              IO.copy(io, file)
            end
          ensure
            io.close
          end
          path
        rescue ex
          File.delete?(path)
          raise ex
        end
      end
    end
  end
end
