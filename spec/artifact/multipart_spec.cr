# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "http"
require "../../src/artifact/uploader"
require "../../src/artifact/store"
require "../../src/artifact/access"
require "../../src/artifact/grants"
require "../../src/artifact/multipart"
require "../../src/doctype"
require "../../src/document"
require "../../src/mutation/client"
require "../../src/rbac"
require "../../src/http/server"
require "../support/http_helper"
require "../support/http_helpers"
require "digest/sha256"

# Step 5 of the artifact system: multipart intake.
#
# Files covered:
#   - src/artifact/multipart.cr — `Artifact::Multipart.parse` /
#     `upload_files` (the `$content` + file-part wire format).
#   - src/document/routes.cr — multipart branch on `POST /Api/{domain}/{doctype}`
#     and `PATCH /Api/{domain}/{doctype}/{id}`.
#
# Specs walk every documented rule:
#   1. multipart create is atomic — the document and the owner row land
#      together, and a failed create rolls back both.
#   2. a file part substitutes its artifact id into the document JSON at the
#      normalized field path.
#   3. the client `Content-Type` is ignored — mime comes from magic bytes.
#   4. an oversized upload returns 413.
#   5. a `$content` part is required (422 without it).
#   6. a file part whose field path is not a `file` field fails 422.
#   7. multipart update appends a new owner row for the replaced file.
#   8. multipart PATCH applies class and row gates before upload.
#   9. denied PATCH requests leave artifact rows and stored objects unchanged.

HTTPTest.init

DOMAIN_MP   = "artmulti"
MP_BOUNDARY = "facet-test-boundary"

# Builds a multipart request body with a `$content` JSON part and one file
# part per `{path, bytes, filename}` entry. Returns the request.
private def multipart_request(method : String, path : String, content_json : String, files : Array({String, Bytes, String}))
  io = IO::Memory.new
  HTTP::FormData.build(io, MP_BOUNDARY) do |form|
    form.field("$content", content_json)
    files.each do |(field_path, bytes, filename)|
      metadata = HTTP::FormData::FileMetadata.new(filename: filename)
      form.file(field_path, IO::Memory.new(bytes), metadata)
    end
  end
  headers = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=#{MP_BOUNDARY}"}
  HTTP::Request.new(method, path, headers, io.to_s)
end

private def truncate_multipart_tables
  with_db &.exec("TRUNCATE mutations, projections, artifact_references, artifact_grants, artifact_owners, artifacts RESTART IDENTITY CASCADE")
end

# Clean slate between inlined scenarios of one merged example.
private def multipart_reset_truncate : Nil
  truncate_multipart_tables
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

# Inline Lua script so the doctype can declare actions if needed.
MP_PUBLISH_SCRIPT = <<-LUA
  local export = {}
  function export.publish_artifact(ctx, args)
    return ctx.root
  end
  return export
LUA

# Builds a doctype with a `file` field. Optional parts are an `items` array
# and an `owner_id` field with a `mine` scope. Returns `{doctype, doc_id}`.
private def setup_multipart_doctype(db, doctype = "Asset", with_array = false, with_owner_scope = false)
  ensure_domain(db, DOMAIN_MP)
  file_type = Facet::Doctype::FieldType.parse("file")
  fields = {} of String => Facet::Doctype::FieldDefinition
  fields["file"] = Facet::Doctype::FieldDefinition.new(type: file_type)
  scopes = {} of String => Facet::Doctype::NamedScope
  if with_array
    object_type = Facet::Doctype::FieldType.parse("object")
    array_type = Facet::Doctype::FieldType.parse("array")
    fields["items"] = Facet::Doctype::FieldDefinition.new(
      type: array_type,
      items: Facet::Doctype::FieldDefinition.new(
        type: object_type,
        properties: {
          "file" => Facet::Doctype::FieldDefinition.new(type: file_type),
        } of String => Facet::Doctype::FieldDefinition,
      ),
    )
  end
  if with_owner_scope
    string_type = Facet::Doctype::FieldType.parse("string")
    fields["owner_id"] = Facet::Doctype::FieldDefinition.new(type: string_type)
    scopes["mine"] = Facet::Doctype::NamedScope.new(
      name: "mine",
      where: {"owner_id" => "$self"} of String => String | Array(String),
    )
  end
  defn = Facet::Doctype::DoctypeDefinition.new(
    doctype: doctype,
    domain: DOMAIN_MP,
    fields: fields,
    scopes: scopes,
  )
  Facet::Document::Create.call(
    db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system,
  ).should be_a(Facet::Document::Create::Result)
  {doctype, nil}
end

private def mp_png_bytes : Bytes
  Base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAvCBxjw=")
end

# Counts bytes consumed through `read` while delegating `peek` so the
# multipart parser can take its buffered path without hiding the read count.
private class MultipartCountingIO < IO
  getter bytes_read : Int64 = 0_i64

  def initialize(@inner : IO)
  end

  def read(slice : Bytes) : Int32
    read = @inner.read(slice)
    @bytes_read += read if read > 0
    read
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("MultipartCountingIO is not writable")
  end

  def peek : Bytes?
    @inner.peek
  end
end

private def multipart_parse_env(body : IO) : HTTP::Server::Context
  headers = HTTP::Headers{"Content-Type" => "multipart/form-data; boundary=#{MP_BOUNDARY}"}
  request = HTTP::Request.new("POST", "/Api/#{DOMAIN_MP}/Asset", headers, body: body)
  HTTP::Server::Context.new(request, HTTP::Server::Response.new(IO::Memory.new))
end

private def multipart_tempfile_count : Int32
  Dir.glob(File.join(Dir.tempdir, "facet-multipart*")).size
end

# Returns the artifact id stored in a document's `file` field.
private def doc_file_artifact(db, domain, doctype, doc_id) : String?
  Facet::Mutation::Client.fetch_content(db, domain, doctype, doc_id).as_h["file"]?.try(&.as_s?)
end

# Returns the owner rows for an artifact.
private def owner_rows_for(db, artifact_id) : Array(Facet::Artifact::Store::OwnerRow)
  Facet::Artifact::Store.find_owner_rows(db, artifact_id)
end

private def multipart_auth(
  account_id : String,
  doctype : String,
  actions : Array(String),
  scope : Array(String)? = nil,
)
  permissions = actions.map do |action|
    rbac_perm(action, "#{DOMAIN_MP}.#{doctype}", scope)
  end
  role = rbac_role(permissions, "#{account_id}_multipart_role")
  Facet::RBAC::AuthContext.authenticated(account_id, role)
end

private def create_multipart_document(db, doctype : String, content_json : String) : String
  result = Facet::Document::Create.call(
    db, DOMAIN_MP, doctype, content_json, Facet::RBAC::AuthContext.system,
  )
  result.should be_a(Facet::Document::Create::Result)
  result.as(Facet::Document::Create::Result).projection.id
end

private def create_multipart_tombstone(db, doctype : String) : String
  doc_id = create_multipart_document(db, doctype, %({"owner_id": "alice"}))
  result = Facet::Document::Delete.call(
    db, DOMAIN_MP, doctype, doc_id, Facet::RBAC::AuthContext.system,
  )
  result.should be_a(Facet::Document::Delete::Result)
  doc_id
end

# Returns stored keys for one payload digest. Specs add a unique suffix to
# the PNG bytes so other specs cannot change this count in the shared store.
private def multipart_object_keys(bytes : Bytes) : Array(String)
  prefix = "#{Digest::SHA256.hexdigest(bytes)}/"
  keys = [] of String
  Facet::Artifact::Uploader.each_object do |key, _mtime|
    keys << key if key.starts_with?(prefix)
  end
  keys.sort!
end

private def multipart_upload_snapshot(db, bytes : Bytes)
  {
    rows: {
      artifacts:  db.query_one("SELECT COUNT(*) FROM artifacts", as: Int64),
      owners:     db.query_one("SELECT COUNT(*) FROM artifact_owners", as: Int64),
      references: db.query_one("SELECT COUNT(*) FROM artifact_references", as: Int64),
      grants:     db.query_one("SELECT COUNT(*) FROM artifact_grants", as: Int64),
    },
    objects: multipart_object_keys(bytes),
  }
end

private def assert_multipart_no_upload(before, bytes : Bytes)
  with_db do |db|
    multipart_upload_snapshot(db, bytes).should eq(before)
  end
end

private def multipart_patch(
  doc_id : String,
  doctype : String,
  auth : Facet::RBAC::AuthContext,
  bytes : Bytes,
)
  request = multipart_request(
    "PATCH", "/Api/#{DOMAIN_MP}/#{doctype}/#{doc_id}", %({}),
    [{"file", bytes, "patch.png"}],
  )
  call_api_as(request, auth)
end

describe "Artifact multipart intake", tags: "db" do
  before_each { truncate_multipart_tables }

  it "creates a document with a file part, substitutes array paths and rejects oversized or non-file parts" do
    # creates a document with a file part and records an owner row
    with_db do |db|
      setup_multipart_doctype(db)
    end

    req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Asset", %({}), [{"file", mp_png_bytes, "photo.png"}])
    resp = call_api(req)
    assert_http_status(resp, 201)
    doc_id = JSON.parse(resp.body)["meta"]["id"].as_s

    with_db do |db|
      artifact_id = doc_file_artifact(db, DOMAIN_MP, "Asset", doc_id)
      artifact_id.should_not be_nil
      artifact_id.should match(/^[0-9A-HJKMNP-TV-Z]{26}$/)

      owners = owner_rows_for(db, artifact_id.not_nil!)
      owners.size.should eq(1)
      owners.first.domain.should eq(DOMAIN_MP)
      owners.first.doc_type.should eq("Asset")
      owners.first.doc_id.should eq(doc_id)
      owners.first.field_path.should eq("file")

      # The artifact's mime comes from magic bytes, not the client.
      art = Facet::Artifact::Store.find_artifact(db, artifact_id.not_nil!)
      art.not_nil!.mime_type.should eq("image/png")
    end

    # substitutes file parts at normalized array field paths
    multipart_reset_truncate
    with_db do |db|
      setup_multipart_doctype(db, "Gallery", with_array: true)
    end

    req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Gallery", %({"items": [{}, {}]}),
      [{"items[0].file", mp_png_bytes, "a.png"}, {"items[1].file", mp_png_bytes + Bytes.new(1), "b.png"}])
    resp = call_api(req)
    assert_http_status(resp, 201)
    doc_id = JSON.parse(resp.body)["meta"]["id"].as_s

    with_db do |db|
      content = Facet::Mutation::Client.fetch_content(db, DOMAIN_MP, "Gallery", doc_id).as_h
      items = content["items"].as_a
      items.size.should eq(2)
      a_id = items[0].as_h["file"].as_s
      b_id = items[1].as_h["file"].as_s
      a_id.should_not eq(b_id)

      # Distinct owner rows with distinct normalized paths.
      owners_a = owner_rows_for(db, a_id)
      owners_a.first.field_path.should eq("items[0].file")
      owners_b = owner_rows_for(db, b_id)
      owners_b.first.field_path.should eq("items[1].file")
    end

    # returns 413 for an oversized upload
    multipart_reset_truncate
    with_db do |db|
      setup_multipart_doctype(db)
    end

    # Build a payload larger than the test config's max_upload_bytes.
    big = Bytes.new(200_000_000) # 200 MB > 50 MiB default
    req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Asset", %({}), [{"file", big, "big.bin"}])
    resp = call_api(req)
    assert_http_status(resp, 413)

    # returns 422 when a file part names a non-file field
    multipart_reset_truncate
    with_db do |db|
      setup_multipart_doctype(db)
    end

    req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Asset", %({}), [{"name", mp_png_bytes, "x.png"}])
    resp = call_api(req)
    assert_http_status(resp, 422)
    JSON.parse(resp.body)["error"].as_s.should contain("not a file field")
  end

  it "rolls back a failed create and appends a new owner row when a file field is updated" do
    # is atomic — a failed create rolls back the document and the owner row
    with_db do |db|
      setup_multipart_doctype(db)
    end

    # Two file parts: the first is valid, the second names a non-file field.
    # The whole create must roll back — no document, no owner row.
    req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Asset", %({}),
      [{"file", mp_png_bytes, "a.png"}, {"name", mp_png_bytes, "b.png"}])
    resp = call_api(req)
    assert_http_status(resp, 422)

    with_db do |db|
      count = db.query_one(
        "SELECT COUNT(*) FROM projections WHERE domain = $1 AND doc_type = 'Asset'",
        DOMAIN_MP, as: Int64)
      count.should eq(0)
      count_owners = db.query_one("SELECT COUNT(*) FROM artifact_owners", as: Int64)
      count_owners.should eq(0)
    end

    # updates a document's file field and appends a new owner row
    multipart_reset_truncate
    doc_id = nil
    with_db do |db|
      setup_multipart_doctype(db)
    end

    # Create with one file.
    req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Asset", %({}), [{"file", mp_png_bytes, "a.png"}])
    resp = call_api(req)
    assert_http_status(resp, 201)
    doc_id = JSON.parse(resp.body)["meta"]["id"].as_s

    # Update with a different file (distinct bytes → distinct artifact).
    req2 = multipart_request("PATCH", "/Api/#{DOMAIN_MP}/Asset/#{doc_id}", %({}), [{"file", mp_png_bytes + Bytes.new(2), "b.png"}])
    resp2 = call_api(req2)
    assert_http_status(resp2, 200)

    with_db do |db|
      new_artifact = doc_file_artifact(db, DOMAIN_MP, "Asset", doc_id.not_nil!)
      new_artifact.should_not be_nil
      owners = owner_rows_for(db, new_artifact.not_nil!)
      owners.size.should eq(1)
      owners.first.doc_id.should eq(doc_id)
    end
  end

  describe "multipart PATCH access gates" do
    after_each { Fiber.current.auth_context = nil }

    it "stores no upload when the document is missing or the caller lacks a grant" do
      # returns 404 for a missing document and stores no upload
      with_db { |db| setup_multipart_doctype(db) }
      auth = multipart_auth("editor", "Asset", ["read", "update"])
      missing_id = Facet::Util::ScriptHelpers.ulid
      bytes = mp_png_bytes + Facet::Util::ScriptHelpers.ulid.to_slice
      before = with_db { |db| multipart_upload_snapshot(db, bytes) }

      response = multipart_patch(missing_id, "Asset", auth, bytes)

      assert_http_status(response, 404)
      assert_multipart_no_upload(before, bytes)

      # returns 403 before upload when a live document caller has no update grant
      multipart_reset_truncate
      doc_id = with_db do |db|
        setup_multipart_doctype(db)
        create_multipart_document(db, "Asset", %({}))
      end
      auth = multipart_auth("reader", "Asset", ["read"])
      bytes = mp_png_bytes + Facet::Util::ScriptHelpers.ulid.to_slice
      before = with_db { |db| multipart_upload_snapshot(db, bytes) }

      response = multipart_patch(doc_id, "Asset", auth, bytes)

      assert_http_status(response, 403)
      assert_multipart_no_upload(before, bytes)

      # applies the class gate before row access for a missing document
      multipart_reset_truncate
      with_db { |db| setup_multipart_doctype(db) }
      auth = multipart_auth("reader", "Asset", ["read"])
      missing_id = Facet::Util::ScriptHelpers.ulid
      bytes = mp_png_bytes + Facet::Util::ScriptHelpers.ulid.to_slice
      before = with_db { |db| multipart_upload_snapshot(db, bytes) }

      response = multipart_patch(missing_id, "Asset", auth, bytes)

      assert_http_status(response, 403)
      assert_multipart_no_upload(before, bytes)
    end

    it "handles visible and invisible tombstones without storing an upload" do
      # returns 410 for a visible tombstone and stores no upload
      doc_id = with_db do |db|
        setup_multipart_doctype(db, "ScopedAsset", with_owner_scope: true)
        create_multipart_tombstone(db, "ScopedAsset")
      end
      auth = multipart_auth("alice", "ScopedAsset", ["read", "update"], ["$mine"])
      bytes = mp_png_bytes + Facet::Util::ScriptHelpers.ulid.to_slice
      before = with_db { |db| multipart_upload_snapshot(db, bytes) }

      response = multipart_patch(doc_id, "ScopedAsset", auth, bytes)

      assert_http_status(response, 410)
      assert_multipart_no_upload(before, bytes)

      # returns 404 for an invisible tombstone and stores no upload
      multipart_reset_truncate
      doc_id = with_db do |db|
        setup_multipart_doctype(db, "ScopedAsset", with_owner_scope: true)
        create_multipart_tombstone(db, "ScopedAsset")
      end
      auth = multipart_auth("bob", "ScopedAsset", ["read", "update"], ["$mine"])
      bytes = mp_png_bytes + Facet::Util::ScriptHelpers.ulid.to_slice
      before = with_db { |db| multipart_upload_snapshot(db, bytes) }

      response = multipart_patch(doc_id, "ScopedAsset", auth, bytes)

      assert_http_status(response, 404)
      assert_multipart_no_upload(before, bytes)
    end
  end

  describe "Multipart.parse limits" do
    it "enforces part, content, count and body caps and cleans up tempfiles on failures" do
      # rejects an oversized file part while streaming and deletes the tempfile
      body_io = IO::Memory.new
      HTTP::FormData.build(body_io, MP_BOUNDARY) do |form|
        form.field("$content", %({}))
        form.file("file", IO::Memory.new(Bytes.new(100_000, 0x61_u8)),
          HTTP::FormData::FileMetadata.new(filename: "big.bin"))
      end
      body = body_io.to_s
      counting = MultipartCountingIO.new(IO::Memory.new(body))
      env = multipart_parse_env(counting)
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(env, max_part_bytes: 1024_i64)

      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(413)
      err.message.should contain("maximum allowed size")
      counting.bytes_read.should be < 10_000_i64
      multipart_tempfile_count.should eq(before)

      # rejects an oversized '$content' part and cleans up earlier file tempfiles
      body_io = IO::Memory.new
      HTTP::FormData.build(body_io, MP_BOUNDARY) do |form|
        form.file("file", IO::Memory.new(mp_png_bytes),
          HTTP::FormData::FileMetadata.new(filename: "ok.png"))
        form.field("$content", %({"pad": "#{"x" * 4096}"}))
      end
      env = multipart_parse_env(IO::Memory.new(body_io.to_s))
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(env, max_content_bytes: 512_i64)

      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(413)
      multipart_tempfile_count.should eq(before)

      # cleans up spooled file tempfiles when the '$content' part is missing
      body_io = IO::Memory.new
      HTTP::FormData.build(body_io, MP_BOUNDARY) do |form|
        form.file("file", IO::Memory.new(mp_png_bytes),
          HTTP::FormData::FileMetadata.new(filename: "ok.png"))
      end
      env = multipart_parse_env(IO::Memory.new(body_io.to_s))
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(env)

      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(422)
      multipart_tempfile_count.should eq(before)

      # rejects a multipart request whose total body exceeds the request cap
      part = Bytes.new(90_000, 0x61_u8)
      req = multipart_request("POST", "/Api/#{DOMAIN_MP}/Asset", %({}),
        [{"file", part, "a.bin"}, {"other", part, "b.bin"}])
      env = HTTP::Server::Context.new(req, HTTP::Server::Response.new(IO::Memory.new))
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(
        env, max_part_bytes: 100_000_i64, max_content_bytes: 1024_i64)

      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(413)
      multipart_tempfile_count.should eq(before)

      # rejects many tiny file parts once the part cap is reached and cleans up tempfiles
      part_count = 500
      io = IO::Memory.new
      HTTP::FormData.build(io, MP_BOUNDARY) do |form|
        form.field("$content", %({}))
        part_count.times do |i|
          form.file("file", IO::Memory.new(Bytes.new(0)),
            HTTP::FormData::FileMetadata.new(filename: "f#{i}.txt"))
        end
      end
      env = multipart_parse_env(IO::Memory.new(io.to_s))
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(env, max_file_parts: 8)

      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(413)
      err.message.should contain("file part count")
      multipart_tempfile_count.should eq(before)

      # rejects a request with more file parts than the default cap and cleans up
      io = IO::Memory.new
      HTTP::FormData.build(io, MP_BOUNDARY) do |form|
        form.field("$content", %({}))
        (Facet::Artifact::Multipart::MULTIPART_MAX_FILE_PARTS + 1).times do |i|
          form.file("file", IO::Memory.new(Bytes.new(0)),
            HTTP::FormData::FileMetadata.new(filename: "f#{i}.txt"))
        end
      end
      env = multipart_parse_env(IO::Memory.new(io.to_s))
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(env)

      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(413)
      multipart_tempfile_count.should eq(before)

      # returns 422 for malformed multipart framing and cleans up earlier tempfiles
      body = "--#{MP_BOUNDARY}\r\n" \
             "Content-Disposition: form-data; name=\"file\"; filename=\"a.png\"\r\n\r\n" \
             "partial-body-without-closing-boundary"
      env = multipart_parse_env(IO::Memory.new(body))
      before = multipart_tempfile_count

      result = Facet::Artifact::Multipart.parse(env)

      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should contain("Invalid multipart body")
      multipart_tempfile_count.should eq(before)
    end
  end
end
