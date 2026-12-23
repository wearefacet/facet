# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../support/stub_event_manager"
require "../../src/hooks"
require "../../src/event/message"
require "../../src/event/in_process_manager"

# F07-N6 — one hook fire per source event.
#
# The hooks `Event::Manager` runs one stream subscriber (consumer group) per
# owning domain, and every subscriber reads the same source channel. Two
# filters keep the fan-out at one fire per hook:
#
# 1. `SubscriptionRegistry#dispatch_subscriptions` delivers a message only to
#    the subscriptions of the domain whose subscriber read it.
# 2. `Hooks::Handler#call` runs only the hooks owned by that domain.
#
# Without both, D owning domains on one source doctype fire each hook D²
# times.

# Builds a Lua event hook that writes a marker Note into the owning domain.
private def f07n6_script(body : String) : String
  <<-LUA
    local export = {}
    function export.on_event(ctx)
      pcall(document.create, 'Note', '{"body": "#{body}"}')
    end
    return export
  LUA
end

# Builds an event-hook entry hash for a `core.Domain` document.
private def f07n6_hook_entry(id : String, script : String, source_domain : String, source_doc_type : String)
  {
    "id"     => id,
    "kind"   => "event",
    "script" => script,
    "source" => {"domain" => source_domain, "doc_type" => source_doc_type},
  }
end

# Writes a hooks array onto a `core.Domain` document, bypassing the
# authoring gate (this spec covers the runtime dispatch path).
private def f07n6_upsert_domain_with_hook(db, owning_domain : String, hooks_array : Array) : Nil
  exists = db.query_one?(
    "SELECT 1 FROM projections WHERE domain='core' AND doc_type='Domain' AND id=$1 AND deleted_at IS NULL",
    owning_domain,
    as: Int32,
  )
  body = {"hooks" => hooks_array}.to_json
  if exists.nil?
    Facet::Mutation::Client.create(
      db, "core", "Domain",
      doc_id: owning_domain,
      content: body,
      actioner_id: "system:test",
    )
  else
    Facet::Mutation::Client.update(
      db, "core", "Domain", owning_domain,
      diff_json: %({"set": [{"path": ["hooks"], "value": #{hooks_array.to_json}}]}),
    )
  end
end

# Files one active grant from `producer` to `consumer` on `doctype`.
# `upsert_grant` keys on the producer alone, so two consumers of the same
# producer need two distinct grant documents.
private def f07n6_grant(db, producer : String, consumer : String, doctype : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "DomainGrant",
    doc_id: Facet::Util::ScriptHelpers.ulid,
    content: %({"consumer_domain": "core.Domain.#{consumer}", "resources": [{"doctype": "#{doctype}", "tags": ["default"]}], "active": true}),
    meta: %({"parent_id": #{producer.to_json}}),
    actioner_id: "system",
  )
  Facet::Grants::Registry.mark_stale
end

# Seeds the `crm.Contact` source doctype and one live document.
private def f07n6_seed_source(db) : Nil
  ensure_domain(db, "crm")
  Facet::Mutation::Client.create(
    db, "core", "DocType", doc_id: "crm.Contact",
    content: %({"doctype": "Contact", "domain": "crm", "fields": {"name": {"type": "string"}}}),
    actioner_id: "system:test",
  )
  Facet::Mutation::Client.create(
    db, "crm", "Contact", doc_id: "c-1",
    content: %({"name": "Ada"}),
    actioner_id: "system:test",
  )
end

# Seeds the `<domain>.Note` marker doctype the hook scripts write into.
private def f07n6_seed_note(db, domain : String) : Nil
  Facet::Mutation::Client.create(
    db, "core", "DocType", doc_id: "#{domain}.Note",
    content: %({"doctype": "Note", "domain": "#{domain}", "fields": {"body": {"type": "string"}}}),
    actioner_id: "system:test",
  )
end

private def f07n6_note_bodies(db, domain : String) : Array(String)
  db.query_all(
    <<-SQL,
      SELECT content->>'body' FROM projections
      WHERE domain=$1 AND doc_type='Note' AND deleted_at IS NULL
        AND content ? 'body'
    SQL
    domain,
    as: String
  )
end

# Builds the wire shape the `Event::Manager` hands the handler.
private def f07n6_message(domain : String, doc_type : String, event_name : String, source_id : String) : Facet::Event::Message
  Facet::Event::Message.new(
    content: JSON::Any.new({"id" => JSON::Any.new(source_id)}),
    headers: {
      "domain"   => JSON::Any.new(domain),
      "doc_type" => JSON::Any.new(doc_type),
      "event"    => JSON::Any.new(event_name),
    },
  )
end

# Seeds two owning domains (`sales`, `support`) that each declare one event
# hook on the same source doctype (`crm.Contact`), plus the grants that
# admit the foreign fires.
private def f07n6_seed_two_owners(db) : Nil
  f07n6_seed_source(db)
  f07n6_seed_note(db, "sales")
  f07n6_seed_note(db, "support")
  clear_grants(db)

  f07n6_upsert_domain_with_hook(db, "sales", [
    f07n6_hook_entry("h-sales", f07n6_script("sales"), "crm", "Contact"),
  ])
  f07n6_upsert_domain_with_hook(db, "support", [
    f07n6_hook_entry("h-support", f07n6_script("support"), "crm", "Contact"),
  ])

  f07n6_grant(db, "crm", "sales", "Contact")
  f07n6_grant(db, "crm", "support", "Contact")
end

describe "F07-N6 — one hook fire per source event" do
  # ── Dispatcher scope ────────────────────────────────────────────────

  describe Facet::Event::SubscriptionRegistry do
    it "delivers a message only to the subscriptions of the reading domain" do
      manager = Facet::Event::InProcessManager.new
      seen = [] of String
      manager.subscribe_resource_stream("sales", "crm:Contact") { |_msg| seen << "sales"; nil }
      manager.subscribe_resource_stream("support", "crm:Contact") { |_msg| seen << "support"; nil }

      channel = "FACET:RESOURCE:crm:Contact"
      msg = f07n6_message("crm", "Contact", "updated", "c-1")

      manager.dispatch_subscriptions(channel, msg, domain: "sales")
      seen.should eq(["sales"])

      seen.clear
      manager.dispatch_subscriptions(channel, msg, domain: "support")
      seen.should eq(["support"])

      # The in-memory publish path dispatches without a domain scope —
      # every matching subscription still runs once.
      seen.clear
      manager.dispatch_subscriptions(channel, msg)
      seen.sort.should eq(["sales", "support"])
    end
  end

  # ── Handler scope ───────────────────────────────────────────────────

  describe Facet::Hooks::Handler, tags: "db" do
    it "runs only the consuming domain's hook when two domains hook one source" do
      with_db do |db|
        restore_seeded_baseline(db)
        f07n6_seed_two_owners(db)

        registry = Facet::Hooks::Registry.new
        registry.build(db)
        handler = Facet::Hooks::Handler.new(registry)

        msg = f07n6_message("crm", "Contact", "updated", "c-1")

        # One message read per owning-domain subscriber.
        handler.call(msg, "sales")
        handler.call(msg, "support")

        f07n6_note_bodies(db, "sales").should eq(["sales"])
        f07n6_note_bodies(db, "support").should eq(["support"])
      end
    end

    it "keeps the single-owning-domain case at one fire" do
      with_db do |db|
        restore_seeded_baseline(db)
        f07n6_seed_source(db)
        f07n6_seed_note(db, "sales")
        clear_grants(db)
        f07n6_upsert_domain_with_hook(db, "sales", [
          f07n6_hook_entry("h-sales", f07n6_script("sales"), "crm", "Contact"),
        ])
        f07n6_grant(db, "crm", "sales", "Contact")

        registry = Facet::Hooks::Registry.new
        registry.build(db)
        handler = Facet::Hooks::Handler.new(registry)

        msg = f07n6_message("crm", "Contact", "updated", "c-1")
        handler.call(msg, "sales")

        f07n6_note_bodies(db, "sales").should eq(["sales"])

        # A domain that owns no hook on the source runs nothing.
        handler.call(msg, "support")
        f07n6_note_bodies(db, "sales").should eq(["sales"])
      end
    end
  end

  # ── Manager wiring ──────────────────────────────────────────────────

  describe Facet::Hooks::Manager, tags: ["db", "redis"] do
    it "wires one subscription per owning domain and each read runs one hook" do
      with_db do |db|
        restore_seeded_baseline(db)
        f07n6_seed_two_owners(db)

        stub = StubEventManager.new
        mgr = Facet::Hooks::Manager.new(
          config: Facet::Config.instance,
          service_id: "test-f07n6",
          event_manager: stub,
        )
        begin
          mgr.start(db)

          subs = stub.subscriptions.select { |s| s.channel == "FACET:RESOURCE:crm:Contact" }
          subs.map(&.domain).sort!.should eq(["sales", "support"])

          # One read per owning-domain subscriber — the dispatcher scopes
          # each read to the reading domain.
          msg = f07n6_message("crm", "Contact", "updated", "c-1")
          subs.each(&.block.call(msg))

          f07n6_note_bodies(db, "sales").should eq(["sales"])
          f07n6_note_bodies(db, "support").should eq(["support"])
        ensure
          mgr.try(&.stop)
        end
      end
    end
  end
end
