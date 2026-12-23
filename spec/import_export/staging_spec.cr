# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "file_utils"
require "../../src/document"
require "../../src/import_export/staging"

# `Staging.read_capped_body` spools the live request body. Once the cap is
# crossed it must drain the rest up to a hard ceiling before answering 413 —
# otherwise the edge (Caddy) sees a half-read upstream exchange and reports
# 502 instead of relaying the 413.

# An IO that yields `size` filler bytes without allocating them, and counts
# how many were read. `pos` is the number of bytes the reader consumed.
private class FillerIO < IO
  getter pos : Int64 = 0

  def initialize(@size : Int64, @byte : UInt8 = 0x61_u8)
  end

  def read(slice : Bytes) : Int32
    remaining = @size - @pos
    return 0 if remaining <= 0
    n = Math.min(remaining, slice.size.to_i64).to_i
    slice[0, n].fill(@byte)
    @pos += n
    n
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("FillerIO is not writable")
  end
end

private def capped_body_env(
  io : IO,
  target : String = "/Api/x/Y/import",
  content_type : String? = nil,
) : HTTP::Server::Context
  headers = HTTP::Headers.new
  headers["Content-Type"] = content_type if content_type
  request = HTTP::Request.new("POST", target, headers: headers, body: io)
  HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
end

private def with_staging_temp_dir(& : String -> Nil) : Nil
  dir = File.join(Dir.tempdir, "facet-staging-spec-#{Facet::Util::ScriptHelpers.ulid}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def create_staging_doctype(db : DB::Connection, domain : String, doctype : String) : Nil
  ensure_domain(db, domain)
  schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
  Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system)
    .should be_a(Facet::Document::Create::Result)
end

private def staged_manifest_entries(
  db : DB::Connection,
  artifact_id : String,
) : Tuple(Int32, Array(Facet::ImportExport::Manifest::Entry))
  artifact = Facet::Artifact::Store.find_artifact(db, artifact_id).not_nil!
  io = Facet::Artifact::Uploader.open(artifact.path)
  begin
    reader = Facet::ImportExport::Manifest.open(io)
    entries = [] of Facet::ImportExport::Manifest::Entry
    while entry = reader.next_entry
      entries << entry
    end
    {reader.row_count, entries}
  ensure
    io.close
  end
end

describe Facet::ImportExport::Staging do
  before_each do
    Facet::Config.reset!
    Facet::Config.instance
  end

  describe ".read_capped_body" do
    it "spools within the cap and drains before answering 413" do
      # spools a body within the cap and closes the anonymous file
      cap = Facet::Config.instance.artifact.max_upload_bytes
      io = FillerIO.new(cap)
      context = capped_body_env(io)

      with_staging_temp_dir do |dir|
        result = Facet::ImportExport::Staging.read_capped_body(context, dir)
        body = result.as(Facet::ImportExport::Staging::SpooledBody)
        begin
          body.file.size.should eq(cap)
          io.pos.should eq(cap)
          File.exists?(body.path).should be_false
          body.file.closed?.should be_false
        ensure
          body.close
        end
        body.file.closed?.should be_true
        File.exists?(body.path).should be_false
        Dir.children(dir).should be_empty
      end

      # drains the body and removes the spool before answering 413
      cap = Facet::Config.instance.artifact.max_upload_bytes
      io = FillerIO.new(cap + 1)
      context = capped_body_env(io)

      with_staging_temp_dir do |dir|
        result = Facet::ImportExport::Staging.read_capped_body(context, dir)
        result.should be_a(Facet::ImportExport::Staging::BodyError)
        result.as(Facet::ImportExport::Staging::BodyError).status.should eq(413)
        io.pos.should eq(cap + 1)
        Dir.children(dir).should be_empty
      end

      # stops draining past the hard ceiling and removes the spool
      cap = Facet::Config.instance.artifact.max_upload_bytes
      size = cap * 2 + 1_000_000
      io = FillerIO.new(size)
      context = capped_body_env(io)

      with_staging_temp_dir do |dir|
        result = Facet::ImportExport::Staging.read_capped_body(context, dir)
        result.should be_a(Facet::ImportExport::Staging::BodyError)
        result.as(Facet::ImportExport::Staging::BodyError).status.should eq(413)
        io.pos.should be < size
        Dir.children(dir).should be_empty
      end
    end
  end

  describe ".detect_format" do
    it "sniffs JSON from the spool and closes it when the format is refused" do
      # sniffs a JSON array from the spool without loading it as a string
      with_staging_temp_dir do |dir|
        env = capped_body_env(IO::Memory.new(" \n [{\"content\": {}}]"))
        body = Facet::ImportExport::Staging.read_capped_body(env, dir)
          .as(Facet::ImportExport::Staging::SpooledBody)
        begin
          Facet::ImportExport::Staging.detect_format(env, body).should eq("json")
          File.exists?(body.path).should be_false
        ensure
          body.close
        end
      end

      # closes the spool when the format is refused
      with_staging_temp_dir do |dir|
        env = capped_body_env(IO::Memory.new("not an import"), "/Api/x/Y/import?format=xml")
        body = Facet::ImportExport::Staging.read_capped_body(env, dir)
          .as(Facet::ImportExport::Staging::SpooledBody)
        path = body.path

        Facet::ImportExport::Staging.detect_format(env, body).should be_nil
        File.exists?(path).should be_false
        Dir.children(dir).should be_empty
      end
    end
  end

  describe ".stage_import", tags: "db" do
    it "stages JSON and CSV manifests and refuses over-row-cap files" do
      # preserves JSON ids and supplied flags in a sequential manifest
      with_temp_doctype("stagejson") do |db, domain, dt|
        create_staging_doctype(db, domain, dt)
        supplied_id = "json-supplied"
        text = %([{"id": "#{supplied_id}", "content": {"name": "a"}}, {"content": {"name": "b"}}])

        with_staging_temp_dir do |dir|
          body = Facet::ImportExport::Staging.read_capped_body(
            capped_body_env(IO::Memory.new(text)), dir).as(Facet::ImportExport::Staging::SpooledBody)
          staged = Facet::ImportExport::Staging.stage_import(db, domain, dt, "json", body, dir)
          result = staged.as(Facet::ImportExport::Staging::StagedResult)

          result.row_count.should eq(2)
          Dir.children(dir).should be_empty
          row_count, entries = staged_manifest_entries(db, result.manifest_artifact.artifact_id)
          row_count.should eq(2)
          entries[0].id.should eq(supplied_id)
          entries[0].supplied.should be_true
          entries[1].id.should_not be_empty
          entries[1].supplied.should be_false

          artifact = Facet::Artifact::Store.find_artifact(db, result.file_artifact.artifact_id).not_nil!
          io = Facet::Artifact::Uploader.open(artifact.path)
          begin
            io.gets_to_end.should eq(text)
          ensure
            io.close
          end
        end
      end

      # preserves CSV ids, supplied flags, and data-row numbers
      with_temp_doctype("stagecsv") do |db, domain, dt|
        create_staging_doctype(db, domain, dt)

        with_staging_temp_dir do |dir|
          text = "id,name\ncsv-supplied,a\n,b\n"
          staged = Facet::ImportExport::Staging.stage_import(db, domain, dt, "csv", text, dir)
          result = staged.as(Facet::ImportExport::Staging::StagedResult)
          row_count, entries = staged_manifest_entries(db, result.manifest_artifact.artifact_id)
          row_count.should eq(2)
          entries[0].id.should eq("csv-supplied")
          entries[0].supplied.should be_true
          entries[1].id.should_not be_empty
          entries[1].supplied.should be_false
          Dir.children(dir).should be_empty

          bad = Facet::ImportExport::Staging.stage_import(
            db, domain, dt, "csv", "id,name\n,a\n,b,extra\n", dir)
          bad.as(Facet::ServiceError).message.should contain("row 2")
          Dir.children(dir).should be_empty
        end
      end

      # refuses an over-row-cap file before artifacts and removes every temp file
      original = Facet::Config.instance
      Facet::Config.instance = Facet::Config.new(
        artifact_grant_secret: original.artifact_grant_secret,
        secrets: original.secrets,
        import_export: Facet::Config::ImportExportConfig.new(max_import_rows: 2),
        cache: Facet::Config::CacheConfig.new(staleness_ttl_s: 0),
      )
      begin
        with_temp_doctype("stagecap") do |db, domain, dt|
          create_staging_doctype(db, domain, dt)
          text = %([{"content": {"name": "a"}}, {"content": {"name": "b"}}, {"content": {"name": "c"}}])

          with_staging_temp_dir do |dir|
            body = Facet::ImportExport::Staging.read_capped_body(
              capped_body_env(IO::Memory.new(text)), dir).as(Facet::ImportExport::Staging::SpooledBody)
            staged = Facet::ImportExport::Staging.stage_import(db, domain, dt, "json", body, dir)
            error = staged.as(Facet::ServiceError)
            error.status.should eq(422)
            error.message.should contain("more than 2 rows")
            error.message.should contain("import_export.max_import_rows")

            artifacts = db.query_one(
              "SELECT COUNT(*) FROM artifacts WHERE filename LIKE $1",
              "#{domain}.#{dt}%", as: Int64)
            artifacts.should eq(0)
            Dir.children(dir).should be_empty
          end
        end
      ensure
        Facet::Config.instance = original
      end
    end
  end
end
