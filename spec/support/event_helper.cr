# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Event helper ─────────────────────────────────────────────────────────────
#
# Typed accessor for the in-process event manager that spec_helper installs
# on `Facet::Event::Publisher`. Import/export job specs use it to read and
# clear recorded events between steps.

require "json"
require "../../src/event/message"
require "../../src/mutation/client"
require "../../src/util/script_helpers"

def event_manager : Facet::Event::InProcessManager
  Facet::Event::Publisher.manager.as(Facet::Event::InProcessManager)
end

# Builds an event message in the wire shape the Event::Manager hands a handler.
def event_source_message(domain, doc_type, event_name, source_id, *, reentrant = false) : Facet::Event::Message
  headers = {
    "domain"   => JSON::Any.new(domain),
    "doc_type" => JSON::Any.new(doc_type),
    "event"    => JSON::Any.new(event_name),
  }
  headers["reentrant"] = JSON::Any.new(true) if reentrant
  Facet::Event::Message.new(
    content: JSON::Any.new({"id" => JSON::Any.new(source_id)}),
    headers: headers,
  )
end

# Registers an aggregate-root host doctype with a `comments` sidecar segment.
def register_host_doctype_with_comments(host_domain : String, host_doctype : String) : Nil
  with_db do |db|
    ensure_domain(db, host_domain)
    body = %({
      "doctype": "#{host_doctype}",
      "domain": "#{host_domain}",
      "aggregate_root": true, "search": "{{ display_name }}",
      "fields": {
        "name": { "type": "string" }
      },
      "sidecars": {
        "comments": { "doctype": "core.Comment", "column": "target" }
      }
    })
    Facet::Doctype::DefinitionStore.cache.clear
    result = Facet::Document::Create.call(db, "core", "DocType", body, Facet::RBAC::AuthContext.system)
    raise "host doctype create failed: #{result}" unless result.is_a?(Facet::Document::Create::Result)
  end
end

# Creates a host document and returns its id.
def create_sidecar_test_host(host_domain : String, host_doctype : String, name : String) : String
  with_db do |db|
    doc_id = Facet::Util::ScriptHelpers.ulid
    Facet::Mutation::Client.create(
      db, host_domain, host_doctype,
      doc_id: doc_id,
      content: %({"name": #{name.to_json}}),
      actioner_id: "system",
    )
    doc_id
  end
end

# Creates a sidecar `core.Comment` record pointing at the given host id.
def create_sidecar_test_comment(host_qualified : String, body : String) : String
  with_db do |db|
    comment_id = Facet::Util::ScriptHelpers.ulid
    Facet::Mutation::Client.create(
      db, "core", "Comment",
      doc_id: comment_id,
      content: %({"target": #{host_qualified.to_json}, "body": #{body.to_json}}),
      actioner_id: "system",
    )
    comment_id
  end
end

# Returns the non-null `body` values of the Note documents under a domain.
def note_bodies(db, owning_domain) : Array(String)
  db.query_all(
    <<-SQL,
      SELECT content->>'body' FROM projections
      WHERE domain=$1 AND doc_type='Note' AND deleted_at IS NULL
        AND content ? 'body'
    SQL
    owning_domain,
    as: String
  )
end

# Returns true when the Comment record is soft-deleted (tombstoned).
def comment_tombstoned?(comment_id : String) : Bool
  with_db do |db|
    deleted_at = db.query_one?(
      "SELECT deleted_at FROM projections WHERE domain = 'core' AND doc_type = 'Comment' AND id = $1",
      comment_id,
      as: Time?,
    )
    !deleted_at.nil?
  end
end

# Counts rows in the notifications queue table.
def notification_count(db) : Int64
  db.query_one("SELECT count(*) FROM notifications", as: Int64)
end

# Seeds the `core.Comment` sidecar doctype from the production seed.
def seed_comment_doctype : Nil
  with_db do |db|
    ensure_domain(db, "core")
    dir = File.join(__DIR__, "..", "..", "data", "seeds", "core.Comment")
    content = parse_seed_definition_with_script(dir)
    Facet::Doctype::DefinitionStore.cache.clear
    result = Facet::Document::Create.call(db, "core", "DocType", content, Facet::RBAC::AuthContext.system)
    raise "sidecar doctype seed failed: #{result}" unless result.is_a?(Facet::Document::Create::Result)
  end
end

# Creates a sidecar host document via HTTP and returns its id.
def create_host_document(host_domain : String, host_doctype : String, name : String) : String
  create_doc_id_http(host_domain, host_doctype, %({"name": #{name.to_json}}))
end
