# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/rbac"
require "../../src/mutation/client"
require "../../src/doctype/definition_store"
require "../support/doctype_helper"

private def mb21_seed_doctype(db : DB::Connection, domain : String, doctype : String) : String
  id = "#{domain}.#{doctype}"
  content = {
    "doctype" => doctype,
    "domain"  => domain,
    "fields"  => {"label" => {"type" => "string"}},
  }.to_json
  Facet::Mutation::Client.create(
    db, "core", "DocType", doc_id: id, content: content, actioner_id: "system:test"
  )
  Facet::Doctype::DefinitionStore.invalidate(id)
  id
end

describe "RBAC doctype batch enumeration", tags: "db" do
  it "returns every row once across keyset batches and applies domain filters" do
    with_db do |db|
      domain = "mb21#{unique_suffix}"
      other_domain = "mb21x#{unique_suffix}"
      ensure_domain(db, domain)
      ensure_domain(db, other_domain)
      expected = Array.new(5) { |i| mb21_seed_doctype(db, domain, "T#{i}") }.sort
      mb21_seed_doctype(db, other_domain, "Other")

      batches = [] of Array(Facet::RBAC::ReadEnforcer::DoctypeRow)
      Facet::RBAC::ReadEnforcer.each_doctype_batch(db, domain: domain, batch_size: 2) do |rows|
        batches << rows
      end
      batches.each(&.size.should(be <= 2))
      batches.flat_map(&.map(&.id)).should eq(expected)
    end
  end

  it "keeps RBAC filtering across readable-doctype batches" do
    with_db do |db|
      domain = "mb21r#{unique_suffix}"
      ensure_domain(db, domain)
      4.times { |i| mb21_seed_doctype(db, domain, "T#{i}") }
      role = Facet::RBAC::ActiveRole.new(
        role_id: "mb21_reader",
        visible_tags: Set{"default"},
        permissions: [
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: ["T1"]),
          Facet::RBAC::Permission.new(action: "read", domain: domain, path: ["T3"]),
        ],
      )
      ctx = Facet::RBAC::AuthContext.authenticated("acc_mb21", role)
      pairs = [] of {String, String}
      Facet::RBAC::ReadEnforcer.each_readable_doctype(db, ctx, batch_size: 2) do |batch|
        pairs.concat(batch)
      end
      pairs.should eq([{domain, "T1"}, {domain, "T3"}])
    end
  end
end
