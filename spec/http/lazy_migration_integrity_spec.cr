# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/http/server"
require "../../src/document"
require "../support/http_helper"
require "../support/http_helpers"
require "../support/doctype_helper"

HTTPTest.init

# Lazy migration must never change the lifecycle of a row, and must never
# overwrite a write that committed while the migration ran.

private LAZY_MIGRATION_DOMAIN = "lazymig"

private def define_version(db, doctype, version) : Nil
  script = "local e = {}\nfunction e.create(ctx) end\nfunction e.migrate_from_1(ctx) ctx.root.priority = 'normal' end\nreturn e"
  migrations = version > 1 ? %("migrations": {"1": "migrate_from_1"},) : ""
  body = %({"doctype": "#{doctype}", "domain": "#{LAZY_MIGRATION_DOMAIN}", "schema_version": #{version}, #{migrations} "fields": {"title": {"type": "string"}, "priority": {"type": "string"}}, "script": #{script.to_json}})
  system = Facet::RBAC::AuthContext.system
  if version == 1
    ensure_domain(db, LAZY_MIGRATION_DOMAIN)
    Facet::Doctype::Create.call(db, "core", "DocType", body, system).should be_a(Facet::Doctype::Create::Result)
  else
    Facet::Doctype::Update.call(db, "#{LAZY_MIGRATION_DOMAIN}.#{doctype}", body, system).should be_a(Facet::Doctype::Update::Result)
  end
end

# A document one schema version behind its definition. Returns {doctype, id}.
private def stale_document(*, deleted : Bool = false, pruned : Bool = false) : {String, String}
  doctype = "T#{unique_suffix}"
  with_db do |db|
    define_version(db, doctype, 1)
    id = create_doc_id_http(LAZY_MIGRATION_DOMAIN, doctype, %({"title": "original"}))
    delete_document_http(LAZY_MIGRATION_DOMAIN, doctype, id).status_code.should eq(204) if deleted
    db.exec("UPDATE projections SET content = '{}', links = '[]', search = NULL WHERE id = $1", id) if pruned
    define_version(db, doctype, 2)
    {doctype, id}
  end
end

private def stored(doctype, id) : Facet::Mutation::Client::Projection
  with_db { |db| Facet::Mutation::Client.fetch_projection(db, LAZY_MIGRATION_DOMAIN, doctype, id) }
end

private def request_lazy_migration(kind, doctype, id) : HTTP::Client::Response
  kind == "list" ? list_documents_http(LAZY_MIGRATION_DOMAIN, doctype) : get_document_http(LAZY_MIGRATION_DOMAIN, doctype, id)
end

# Holds the migration's snapshot insert open, so a concurrent request lands
# between the re-read of the row and the write. Yields while it is held.
private def during_lazy_migration(kind, doctype, id, &) : HTTP::Client::Response
  with_db do |admin|
    admin.exec("CREATE OR REPLACE FUNCTION spec_slow_migration() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN PERFORM pg_sleep(0.6); RETURN NEW; END $f$")
    admin.exec("CREATE TRIGGER aaa_spec_slow_migration BEFORE INSERT ON mutations FOR EACH ROW WHEN (NEW.cause_kind = 'migration') EXECUTE FUNCTION spec_slow_migration()")
    begin
      done = Channel(HTTP::Client::Response).new(1)
      spawn { done.send(request_lazy_migration(kind, doctype, id)) }
      sleep 200.milliseconds
      yield
      done.receive
    ensure
      admin.exec("DROP TRIGGER IF EXISTS aaa_spec_slow_migration ON mutations")
    end
  end
end

describe "Lazy migration integrity", tags: "db" do
  it "preserves deleted rows and concurrent writes across list and read paths" do
    # leaves a tombstone deleted when the trash is listed
    doctype, id = stale_document(deleted: true)
    list_documents_http(LAZY_MIGRATION_DOMAIN, doctype, "deleted=true").status_code.should eq(200)
    stored(doctype, id).deleted_at.should_not be_nil

    # does not bring a pruned tombstone back as an empty live document
    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    doctype, id = stale_document(deleted: true, pruned: true)
    list_documents_http(LAZY_MIGRATION_DOMAIN, doctype, "deleted=true").status_code.should eq(200)
    stored(doctype, id).deleted_at.should_not be_nil

    {"list", "read"}.each do |kind|
      # keeps an update that commits during a #{kind}
      db_truncate_mutations
      Facet::Doctype::DefinitionStore.cache.clear
      Facet::Grants::Registry.mark_stale
      Fiber.current.auth_context = nil
      doctype, id = stale_document
      response = during_lazy_migration(kind, doctype, id) do
        patch_document_http(LAZY_MIGRATION_DOMAIN, doctype, id, %({"title": "edited"})).status_code.should eq(200)
      end
      response.status_code.should eq(200)
      stored(doctype, id).content["title"].as_s.should eq("edited")

      # keeps a delete that commits during a #{kind}
      db_truncate_mutations
      Facet::Doctype::DefinitionStore.cache.clear
      Facet::Grants::Registry.mark_stale
      Fiber.current.auth_context = nil
      doctype, id = stale_document
      response = during_lazy_migration(kind, doctype, id) do
        delete_document_http(LAZY_MIGRATION_DOMAIN, doctype, id).status_code.should eq(204)
      end
      response.status_code.should eq(200)
      stored(doctype, id).deleted_at.should_not be_nil
    end
  end
end
