# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/document"
require "json"
require "../../src/rbac"

# Builds a Real principal whose role can read the doctype and sees the
# given tags — the sum field-tag guard under test is orthogonal to the
# read permission, so the 403 must be the only gate that fires.
private def sum_tagged_caller(domain : String, doctype : String, visible : Array(String))
  role = Facet::RBAC::ActiveRole.new(
    role_id: "sum_tag_role",
    visible_tags: Set.new(visible),
    permissions: [Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype])],
  )
  Facet::RBAC::AuthContext.authenticated("sum_tag_account", role)
end

# Builds a Real principal whose role holds no read permission on the
# target doctype at all — the same gate state that makes their list answer
# the non-disclosing empty set. The role keeps the default visible_tags so
# the field-tag guard would fire on a tagged field if the aggregate path
# ran it.
private def agg_no_grant_caller
  role = Facet::RBAC::ActiveRole.new(
    role_id: "agg_no_grant_role",
    visible_tags: Set.new(["default"]),
    permissions: [] of Facet::RBAC::Permission,
  )
  Facet::RBAC::AuthContext.authenticated("agg_no_grant_account", role)
end

# Seeds an aggregate-root parent and an owned child (`member_of`) doctype
# pair for the reserved `parent_id__eq` filter examples.
private def parent_filter_seed_pair(db : DB::Connection, domain : String, parent_dt : String, child_dt : String)
  ensure_domain(db, domain)
  parent_defn = %({"doctype": "#{parent_dt}", "domain": "#{domain}", "aggregate_root": true, "search": "{{ display_name }}", "fields": {"name": {"type": "string"}}, "children": {"parts": {"doctype": "#{child_dt}", "collection": true}}})
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", parent_defn, Facet::RBAC::AuthContext.system))
  child_defn = %({"doctype": "#{child_dt}", "domain": "#{domain}", "member_of": "#{parent_dt}", "fields": {"label": {"type": "string"}}})
  expect_create_success(Facet::Document::Create.call(db, "core", "DocType", child_defn, Facet::RBAC::AuthContext.system))
end

private def parent_filter_create_parent(db : DB::Connection, domain : String, parent_dt : String, name : String) : Facet::Mutation::Client::Projection
  expect_create_success(Facet::Document::Create.call(db, domain, parent_dt, %({"name": "#{name}"}), Facet::RBAC::AuthContext.system)).projection
end

private def parent_filter_create_child(db : DB::Connection, domain : String, child_dt : String, parent_id : String, label : String) : Facet::Mutation::Client::Projection
  expect_create_success(Facet::Document::Create.call(
    db, domain, child_dt, %({"label": "#{label}"}), Facet::RBAC::AuthContext.system,
    meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
  )).projection
end

private def reset_document_list_state
  db_truncate_mutations
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

describe Facet::Document::List, tags: "db" do
  it "covers list filters, pagination, aggregates, sorting, search, migration, trash, and parent filters" do
    # aggregate:count returns an empty items array with the capped total
    # ── aggregate: count ────────────────────────────────────────────────
    #
    # Count mode returns the same `Result` shape with an empty `items` array
    # and `total` reflecting the capped-at-1000 row count. Replicates the
    # normal-list cap semantics so the caller always learns the inclusive
    # upper bound of what matches, irrespective of the page/items supplied.
    with_temp_doctype("listcountbasic") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "status": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      3.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}", "status": "active"}), Facet::RBAC::AuthContext.system))
      end
      2.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "d#{i}", "status": "inactive"}), Facet::RBAC::AuthContext.system))
      end

      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "count")
      result.should be_a(Facet::Document::List::Result)
      r = result.as(Facet::Document::List::Result)
      r.items.should be_empty
      r.total.should eq(5)
      r.more.should be_false
      r.has_next_page.should be_false
    end

    # aggregate:count applies filters the same as a normal list
    reset_document_list_state
    with_temp_doctype("listcountfilter") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "status": {"type": "string", "filters": ["equality"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      3.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}", "status": "active"}), Facet::RBAC::AuthContext.system))
      end
      2.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "d#{i}", "status": "inactive"}), Facet::RBAC::AuthContext.system))
      end

      filtered = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"status__eq" => JSON::Any.new("active")},
        auth_context: Facet::RBAC::AuthContext.system,
        aggregate: "count",
      )
      filtered.should be_a(Facet::Document::List::Result)
      r = filtered.as(Facet::Document::List::Result)
      r.items.should be_empty
      r.total.should eq(3)
    end

    # aggregate:count ignores page and items — reports the full capped total
    reset_document_list_state
    with_temp_doctype("listcountpage") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      4.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      result = Facet::Document::List.call(db, domain, doctype, page: 2, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system, aggregate: "count")
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.should be_empty
      r.total.should eq(4)
      r.more.should be_false
      r.has_next_page.should be_false

      ignored_cap = Facet::Document::List.call(
        db, domain, doctype,
        items_per_page: Facet::Document::List::MAX_ITEMS + 1,
        auth_context: Facet::RBAC::AuthContext.system,
        aggregate: "count",
      )
      c = ignored_cap.as(Facet::Document::List::Result)
      ignored_cap.class.name.should eq("Facet::Document::List::Result")
      c.items.should be_empty
      c.total.should eq(4)
      c.more.should be_false
      c.has_next_page.should be_false
    end

    # supports pagination
    reset_document_list_state
    with_temp_doctype("listpagination") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      3.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "User#{i}"}), Facet::RBAC::AuthContext.system))
      end

      page1 = Facet::Document::List.call(db, domain, doctype, page: 1, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p1 = page1.as(Facet::Document::List::Result)
      page1.class.name.should eq("Facet::Document::List::Result")
      p1.items.size.should eq(2)
      p1.total.should eq(3)
      p1.more.should be_false
      p1.has_next_page.should be_true

      page2 = Facet::Document::List.call(db, domain, doctype, page: 2, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p2 = page2.as(Facet::Document::List::Result)
      page2.class.name.should eq("Facet::Document::List::Result")
      p2.items.size.should eq(1)
      p2.total.should eq(1)
      p2.more.should be_false
      p2.has_next_page.should be_false
    end

    # normal mode counts the real total from the page offset
    reset_document_list_state
    with_temp_doctype("listmoretrue") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      5.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      page1 = Facet::Document::List.call(db, domain, doctype, page: 1, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p1 = page1.as(Facet::Document::List::Result)
      page1.class.name.should eq("Facet::Document::List::Result")
      p1.items.size.should eq(2)
      p1.total.should eq(5)
      p1.more.should be_false
      p1.has_next_page.should be_true

      page2 = Facet::Document::List.call(db, domain, doctype, page: 2, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p2 = page2.as(Facet::Document::List::Result)
      page2.class.name.should eq("Facet::Document::List::Result")
      p2.items.size.should eq(2)
      p2.total.should eq(3)
      p2.more.should be_false
      p2.has_next_page.should be_true

      page3 = Facet::Document::List.call(db, domain, doctype, page: 3, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p3 = page3.as(Facet::Document::List::Result)
      page3.class.name.should eq("Facet::Document::List::Result")
      p3.items.size.should eq(1)
      p3.total.should eq(1)
      p3.more.should be_false
      p3.has_next_page.should be_false
    end

    # accepts a direct page at the service cap
    reset_document_list_state
    with_temp_doctype("listpagecap") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      2.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      at_cap = Facet::Document::List.call(
        db, domain, doctype,
        items_per_page: Facet::Document::List::MAX_ITEMS,
        auth_context: Facet::RBAC::AuthContext.system,
      )
      r = at_cap.as(Facet::Document::List::Result)
      at_cap.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(2)
      r.total.should eq(2)
      r.more.should be_false
      r.has_next_page.should be_false
    end

    # normal mode sets more=false when the result set fits the page exactly
    reset_document_list_state
    with_temp_doctype("listmoreexact") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      4.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      page1 = Facet::Document::List.call(db, domain, doctype, page: 1, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p1 = page1.as(Facet::Document::List::Result)
      page1.class.name.should eq("Facet::Document::List::Result")
      p1.items.size.should eq(2)
      p1.total.should eq(4)
      p1.more.should be_false
      p1.has_next_page.should be_true

      page2 = Facet::Document::List.call(db, domain, doctype, page: 2, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p2 = page2.as(Facet::Document::List::Result)
      page2.class.name.should eq("Facet::Document::List::Result")
      p2.items.size.should eq(2)
      p2.total.should eq(2)
      p2.more.should be_false
      p2.has_next_page.should be_false
    end

    # aggregate:count caps at 1000 and reports more=true at the HTTP layer (total > 1000)
    reset_document_list_state
    with_temp_doctype("listcountcap") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      # 1001 rows: the COUNT subquery wraps with LIMIT 1001, so the count
      # subquery returns 1001. The `Result` carries more=true when the cap
      # is reached (`total > COUNT_CAP`); the HTTP layer turns this into
      # count=1000, more=true. At the List layer we assert the raw cap:
      # `total` is 1001 — the cap protects PostgreSQL from full-table scans
      # but still signals "max reached" to callers.
      1001.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "count")
      r = result.as(Facet::Document::List::Result)
      r.items.should be_empty
      r.total.should eq(1001)
      r.more.should be_true
    end

    # aggregate:count returns 422 for unknown aggregate values
    reset_document_list_state
    with_temp_doctype("listcountbadagg") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "median")
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("Unknown aggregate")
    end

    # answers 422 for a filter key naming an unknown field (B-20)
    reset_document_list_state
    with_temp_doctype("listfilterignore") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"nonexistent__eq" => JSON::Any.new("x")}, auth_context: Facet::RBAC::AuthContext.system)
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("nonexistent")
      err.message.should contain("filterable")
      detail = err.details.try(&.first?)
      detail.should_not be_nil
      detail.try(&.code).should eq("unknown_filter_field")
      detail.try(&.field).should eq("nonexistent__eq")
    end

    # answers 422 for an unparseable created_at bound (B-20)
    reset_document_list_state
    with_temp_doctype("listdtbound") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"created_at__gte" => JSON::Any.new("2026-13-45T99:99:99Z")}, auth_context: Facet::RBAC::AuthContext.system)
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("created_at__gte")
      detail = err.details.try(&.first?)
      detail.should_not be_nil
      detail.try(&.code).should eq("unparseable_filter_value")
      detail.try(&.field).should eq("created_at__gte")
    end

    # answers 422 for an unserved operator on a system column (B-20)
    reset_document_list_state
    with_temp_doctype("listcreatedatmatch") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"created_at__match" => JSON::Any.new("2025-")}, auth_context: Facet::RBAC::AuthContext.system)
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("'match'")
      err.details.try(&.first?).try(&.code).should eq("unsupported_filter_operator")
    end

    # answers 422 unknown_sort_field for `-created` — neither a system column nor a doctype field
    reset_document_list_state
    with_temp_doctype("listsortunk") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "a"}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, sort: ["-created"], auth_context: Facet::RBAC::AuthContext.system)
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should eq("Unknown sort field 'created'")
      detail = err.details.not_nil!.first
      detail.code.should eq("unknown_sort_field")
      detail.field.should eq("created")
    end

    # answers 422 when a sort mixes a valid entry with an unknown field
    reset_document_list_state
    with_temp_doctype("listsortmix") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "a"}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, sort: ["id", "nope"], auth_context: Facet::RBAC::AuthContext.system)
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("'nope'")
    end

    # answers 422 for a bad sort in aggregate count mode
    reset_document_list_state
    with_temp_doctype("listsortcount") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "a"}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, aggregate: "count", sort: ["-created"], auth_context: Facet::RBAC::AuthContext.system)
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
    end

    # aggregate:count answers 403 for a caller with no read access
    reset_document_list_state
    with_temp_doctype("listcountscoped") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      3.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      # A caller with no read permission on the doctype at all is denied
      # the resource class — the same gate state the write side answers
      # 403 for. The class-level check runs before any SQL, so the count
      # never leaks the row total. A caller that holds a read grant gets
      # the scope-narrowed count instead (see the scoped specs above).
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.denied, aggregate: "count")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
    end

    # lists documents of a given doctype
    reset_document_list_state
    with_temp_doctype("listbasic") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Bob"}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should be >= 2
      r.total.should be >= 2
    end

    # filters by id equality via __eq
    reset_document_list_state
    with_temp_doctype("listidfilter") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      alice = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system)).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Bob"}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"id__eq" => JSON::Any.new(alice.id)}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(1)
      r.items[0].id.should eq(alice.id)
    end

    # supports id__between (inclusive ULID range)
    reset_document_list_state
    with_temp_doctype("listidbetween") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      first = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system)).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Bob"}), Facet::RBAC::AuthContext.system))
      third = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Carol"}), Facet::RBAC::AuthContext.system)).projection
      result = Facet::Document::List.call(db, domain, doctype, filters: {"id__between" => JSON.parse(%(["#{first.id}", "#{third.id}"]))}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(3)
    end

    # filters by created_at with tz-offset normalization to UTC
    reset_document_list_state
    with_temp_doctype("listcreatedat") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      alice = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system)).projection
      db.exec("UPDATE projections SET created_at = now() - interval '1 hour' WHERE id = $1", alice.id)
      bob = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Bob"}), Facet::RBAC::AuthContext.system)).projection
      result = Facet::Document::List.call(db, domain, doctype, filters: {"created_at__gte" => JSON::Any.new("#{bob.created_at.to_rfc3339}+00:00")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.map(&.id).should eq([bob.id])
    end

    # filters by updated_at__between with an ISO-8601 array
    reset_document_list_state
    with_temp_doctype("listupdatedatbetween") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      alice = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system)).projection
      lower = (alice.updated_at - 1.minute).to_rfc3339
      upper = (alice.updated_at + 1.minute).to_rfc3339
      result = Facet::Document::List.call(db, domain, doctype, filters: {"updated_at__between" => JSON.parse(%(["#{lower}", "#{upper}"]))}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.any? { |item| item.id == alice.id }.should be_true
    end

    # returns error for unknown doctype
    reset_document_list_state
    with_db do |db|
      result = Facet::Document::List.call(db, "nonexistent", "Unknown", auth_context: Facet::RBAC::AuthContext.system)
      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.status.should eq(404)
      error.message.should contain("Unknown doctype")
    end

    # refuses a direct page above the service cap before doctype resolution
    reset_document_list_state
    with_db do |db|
      result = Facet::Document::List.call(
        db, "missing", "Missing",
        items_per_page: Facet::Document::List::MAX_ITEMS + 1,
        auth_context: Facet::RBAC::AuthContext.system,
      )
      result.should be_a(Facet::ServiceError)
      error = result.as(Facet::ServiceError)
      error.status.should eq(422)
      error.message.should contain("1000")
    end

    # normal mode caps the count at COUNT_CAP and flags more=true
    reset_document_list_state
    with_temp_doctype("listcountcapnormal") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      # COUNT_CAP + 2 rows: the count subquery reads COUNT_CAP + 1 of them,
      # which is enough to know the cap was hit.
      (Facet::Document::List::COUNT_CAP + 2).times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "u#{i}"}), Facet::RBAC::AuthContext.system))
      end

      page1 = Facet::Document::List.call(db, domain, doctype, page: 1, items_per_page: 10, auth_context: Facet::RBAC::AuthContext.system)
      p1 = page1.as(Facet::Document::List::Result)
      p1.items.size.should eq(10)
      p1.total.should eq(Facet::Document::List::COUNT_CAP + 1)
      p1.more.should be_true
      p1.has_next_page.should be_true

      # Offset-relative: page 2 starts 10 rows in, so the window holds the
      # 992 rows still ahead of it — the cap was not hit from here.
      page2 = Facet::Document::List.call(db, domain, doctype, page: 2, items_per_page: 10, auth_context: Facet::RBAC::AuthContext.system)
      p2 = page2.as(Facet::Document::List::Result)
      p2.total.should eq(Facet::Document::List::COUNT_CAP + 2 - 10)
      p2.more.should be_false
      p2.has_next_page.should be_true
    end

    # lazily migrates a stale document in the list result
    reset_document_list_state
    with_temp_doctype("listmig") do |db, domain, dt|
      ensure_domain(db, domain)
      # Create a v1 doctype with a migration script
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.root.priority = ctx.root.priority or 'normal'
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string"}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)

      # Create a document at v1
      doc_result = Facet::Document::Create.call(db, domain, dt, %({"title": "my doc"}), Facet::RBAC::AuthContext.system)
      proj = doc_result.as(Facet::Document::Create::Result).projection

      # Verify it's at v1
      proj.meta["schema_version"].as_i.should eq(1)

      # Update the doctype to v2
      doctype_id = "#{domain}.#{dt}"
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, doctype_id, v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      # List — should trigger lazy migration
      list_result = Facet::Document::List.call(db, domain, dt, auth_context: Facet::RBAC::AuthContext.system)
      list_result.should be_a(Facet::Document::List::Result)
      result = list_result.as(Facet::Document::List::Result)
      result.items.size.should eq(1)
      result.items[0].content["priority"].should eq(JSON.parse(%("normal")))
      result.items[0].meta["schema_version"].as_i.should eq(2)

      # Verify it was persisted
      stored = Facet::Mutation::Client.fetch_projection(db, domain, dt, proj.id)
      stored.meta["schema_version"].as_i.should eq(2)
    end

    # omits a row whose migration no longer matches the list filter
    reset_document_list_state
    with_temp_doctype("listmigfilter") do |db, domain, dt|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.root.priority = 'low'
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string", "filters": ["equality"]}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)

      doc_result = Facet::Document::Create.call(db, domain, dt, %({"title": "my doc", "priority": "high"}), Facet::RBAC::AuthContext.system)
      proj = doc_result.as(Facet::Document::Create::Result).projection

      doctype_id = "#{domain}.#{dt}"
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, doctype_id, v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      list_result = Facet::Document::List.call(
        db, domain, dt,
        filters: {"priority__eq" => JSON::Any.new("high")},
        auth_context: Facet::RBAC::AuthContext.system,
      )
      list_result.should be_a(Facet::Document::List::Result)
      list_result.as(Facet::Document::List::Result).items.should be_empty

      stored = Facet::Mutation::Client.fetch_projection(db, domain, dt, proj.id)
      stored.meta["schema_version"].as_i.should eq(2)
      stored.content["priority"].should eq(JSON.parse(%("low")))
    end

    # queries the primary on a retry when a read connection cannot see the migration
    reset_document_list_state
    domain = "listmigreplica"
    dt = "T#{unique_suffix}"
    doc_id = ""
    with_db do |db|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.root.priority = 'low'
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string", "filters": ["equality"]}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)
      created = Facet::Document::Create.call(db, domain, dt, %({"title": "my doc", "priority": "high"}), Facet::RBAC::AuthContext.system)
      doc_id = created.as(Facet::Document::Create::Result).projection.id
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, "#{domain}.#{dt}", v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)
    end

    Facet::Database.with_db(:read_only) do |ro|
      ro.exec("BEGIN ISOLATION LEVEL REPEATABLE READ")
      ro.query_one("SELECT 1", as: Int32)
      begin
        result = Facet::Document::List.call(
          ro, domain, dt,
          filters: {"priority__eq" => JSON::Any.new("high")},
          auth_context: Facet::RBAC::AuthContext.system,
        )
        result.should be_a(Facet::Document::List::Result)
        result.as(Facet::Document::List::Result).items.should be_empty
      ensure
        ro.exec("ROLLBACK")
      end
    end

    with_db do |db|
      stored = Facet::Mutation::Client.fetch_projection(db, domain, dt, doc_id)
      stored.meta["schema_version"].as_i.should eq(2)
      stored.content["priority"].should eq(JSON.parse(%("low")))
    end

    # returns each row once when a migration changes the sort order between pages
    reset_document_list_state
    with_temp_doctype("listmigsort") do |db, domain, dt|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        if ctx.root.priority == 'a' then
          ctx.root.priority = 'z'
        else
          ctx.root.priority = 'a'
        end
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string"}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)
      doc_a = Facet::Document::Create.call(db, domain, dt, %({"title": "A", "priority": "a"}), Facet::RBAC::AuthContext.system)
        .as(Facet::Document::Create::Result).projection.id
      doc_b = Facet::Document::Create.call(db, domain, dt, %({"title": "B", "priority": "b"}), Facet::RBAC::AuthContext.system)
        .as(Facet::Document::Create::Result).projection.id
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, "#{domain}.#{dt}", v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      page1 = Facet::Document::List.call(
        db, domain, dt,
        sort: ["priority"], page: 1, items_per_page: 1,
        auth_context: Facet::RBAC::AuthContext.system,
      ).as(Facet::Document::List::Result)
      page2 = Facet::Document::List.call(
        db, domain, dt,
        sort: ["priority"], page: 2, items_per_page: 1,
        auth_context: Facet::RBAC::AuthContext.system,
      ).as(Facet::Document::List::Result)

      page1.items[0].id.should eq(doc_b)
      ids = page1.items.map(&.id) + page2.items.map(&.id)
      ids.size.should eq(2)
      ids.to_set.should eq(Set{doc_a, doc_b})
    end

    # asks the client to restart when a migration moves a row across the page boundary
    reset_document_list_state
    with_temp_doctype("listmigboundary") do |db, domain, dt|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        if ctx.root.priority == 'b' then
          ctx.root.priority = '0'
        end
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string"}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)
      Facet::Document::Create.call(db, domain, dt, %({"title": "A", "priority": "a"}), Facet::RBAC::AuthContext.system)
      Facet::Document::Create.call(db, domain, dt, %({"title": "B", "priority": "b"}), Facet::RBAC::AuthContext.system)
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, "#{domain}.#{dt}", v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      result = Facet::Document::List.call(
        db, domain, dt,
        sort: ["priority"], page: 2, items_per_page: 1,
        auth_context: Facet::RBAC::AuthContext.system,
      )
      result.should be_a(Facet::ServiceError)
      result.as(Facet::ServiceError).status.should eq(409)
    end

    # recompiles context-set predicates on the primary after a migration recheck
    reset_document_list_state
    domain = "listmigctx#{unique_suffix(6)}"
    dt = "T#{unique_suffix}"
    doc_id = ""
    membership_id = ""
    with_db do |db|
      domain_content = %({"context_sets": {"my_items": {"from": "Membership", "select": "item", "where": {"account": "$self"}}}})
      Facet::Mutation::Client.create(db, "core", "Domain", doc_id: domain, content: domain_content, actioner_id: "system")
      membership_id = "membership_#{unique_suffix}"
      Facet::Mutation::Client.create(
        db, domain, "Membership",
        doc_id: membership_id,
        content: %({"account": "iam.Account.acc_ctx", "item": "allowed"}),
        actioner_id: "system",
      )
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.root.priority = 'migrated'
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "owner": {"type": "string"}, "priority": {"type": "string"}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "scopes": {"visible": {"where": {"owner": "$my_items"}}}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)
      created = Facet::Document::Create.call(db, domain, dt, %({"title": "my doc", "owner": "allowed"}), Facet::RBAC::AuthContext.system)
      doc_id = created.as(Facet::Document::Create::Result).projection.id
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "scopes": {"visible": {"where": {"owner": "$my_items"}}}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, "#{domain}.#{dt}", v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)
    end

    Facet::Database.with_db(:read_only) do |ro|
      ro.exec("BEGIN ISOLATION LEVEL REPEATABLE READ")
      ro.query_one("SELECT 1", as: Int32)
      begin
        Facet::Database.with_independent_connection(:read_write) do |primary|
          primary.exec(
            "UPDATE projections SET deleted_at = now() WHERE domain = $1 AND doc_type = 'Membership' AND id = $2",
            domain, membership_id,
          )
        end
        ctx = Facet::RBAC::AuthContext.authenticated("acc_ctx", rbac_role([rbac_perm("read", "#{domain}.#{dt}")]))
        result = Facet::Document::List.call(ro, domain, dt, auth_context: ctx, named_scope: "visible")
        result.should be_a(Facet::Document::List::Result)
        page = result.as(Facet::Document::List::Result)
        page.items.should be_empty
        page.total.should eq(0)
      ensure
        ro.exec("ROLLBACK")
      end
    end

    with_db do |db|
      stored = Facet::Mutation::Client.fetch_projection(db, domain, dt, doc_id)
      stored.meta["schema_version"].as_i.should eq(2)
      stored.content["priority"].should eq(JSON.parse(%("migrated")))
    end

    # does not migrate a document that is already at the current schema version
    reset_document_list_state
    with_temp_doctype("listmig2") do |db, domain, dt|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.root.priority = 'normal'
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string"}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)

      doc_result = Facet::Document::Create.call(db, domain, dt, %({"title": "my doc"}), Facet::RBAC::AuthContext.system)
      doc_result.should be_a(Facet::Document::Create::Result)

      # Update doctype to v2
      doctype_id = "#{domain}.#{dt}"
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, doctype_id, v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      # First list triggers migration
      list1 = Facet::Document::List.call(db, domain, dt, auth_context: Facet::RBAC::AuthContext.system)
      list1.should be_a(Facet::Document::List::Result)
      list1.as(Facet::Document::List::Result).items[0].meta["schema_version"].as_i.should eq(2)

      # Second list should not migrate again
      list2 = Facet::Document::List.call(db, domain, dt, auth_context: Facet::RBAC::AuthContext.system)
      list2.should be_a(Facet::Document::List::Result)
      list2.as(Facet::Document::List::Result).items[0].meta["schema_version"].as_i.should eq(2)
    end

    # migrates a mix of stale and already-migrated documents
    reset_document_list_state
    with_temp_doctype("listmig3") do |db, domain, dt|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.root.priority = ctx.root.priority or 'normal'
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}, "priority": {"type": "string"}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)

      # Create two documents at v1
      doc1 = Facet::Document::Create.call(db, domain, dt, %({"title": "doc one"}), Facet::RBAC::AuthContext.system)
      doc2 = Facet::Document::Create.call(db, domain, dt, %({"title": "doc two"}), Facet::RBAC::AuthContext.system)
      proj1 = doc1.as(Facet::Document::Create::Result).projection
      _proj2 = doc2.as(Facet::Document::Create::Result).projection

      # Update doctype to v2
      doctype_id = "#{domain}.#{dt}"
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{fields_json}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, doctype_id, v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      # Migrate doc1 individually via Read first
      Facet::Document::Read.call(db, domain, dt, proj1.id, Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Read::Result)

      # List should migrate doc2 (stale) and leave doc1 (already migrated) alone
      list_result = Facet::Document::List.call(db, domain, dt, auth_context: Facet::RBAC::AuthContext.system)
      list_result.should be_a(Facet::Document::List::Result)
      result = list_result.as(Facet::Document::List::Result)
      result.items.size.should eq(2)
      result.items.all? { |item| item.meta["schema_version"].as_i == 2 }.should be_true
      result.items.all? { |item| item.content["priority"]? == JSON.parse(%("normal")) }.should be_true
    end

    # marks a document with migration_error when migration fails in list
    reset_document_list_state
    with_temp_doctype("listmig4") do |db, domain, dt|
      ensure_domain(db, domain)
      script = <<-LUA
      local export = {}
      function export.create(ctx) end
      function export.migrate_from_1(ctx)
        ctx.error('migration failed')
      end
      return export
      LUA
      fields_json = %({"title": {"type": "string", "required": true}})
      body = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 1, "fields": #{fields_json}, "script": #{script.to_json}})
      defn = Facet::Doctype::DoctypeDefinition.from_json(body)
      Facet::Doctype::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Create::Result)

      doc_result = Facet::Document::Create.call(db, domain, dt, %({"title": "my doc"}), Facet::RBAC::AuthContext.system)
      doc_result.should be_a(Facet::Document::Create::Result)

      doctype_id = "#{domain}.#{dt}"
      v2_fields = %({"title": {"type": "string", "required": true}, "priority": {"type": "string"}})
      v2_schema = %({"doctype": "#{dt}", "domain": "#{domain}", "schema_version": 2, "fields": #{v2_fields}, "migrations": {"1": "migrate_from_1"}, "script": #{script.to_json}})
      Facet::Doctype::Update.call(db, doctype_id, v2_schema, Facet::RBAC::AuthContext.system).should be_a(Facet::Doctype::Update::Result)

      # List — migration fails, document gets migration_error marker in meta
      list_result = Facet::Document::List.call(db, domain, dt, auth_context: Facet::RBAC::AuthContext.system)
      list_result.should be_a(Facet::Document::List::Result)
      result = list_result.as(Facet::Document::List::Result)
      result.items.size.should eq(1)
      # The marker preserves the Lua `ctx.error` text so operators can see why.
      result.items[0].meta["migration_error"].as_s.should contain("migration failed")

      # Second list — should not retry migration
      list2 = Facet::Document::List.call(db, domain, dt, auth_context: Facet::RBAC::AuthContext.system)
      list2.should be_a(Facet::Document::List::Result)
      result2 = list2.as(Facet::Document::List::Result)
      # The persisted marker still carries the Lua reason after retry-blocking.
      result2.items[0].meta["migration_error"].as_s.should contain("migration failed")
    end

    # period range filters preserve containment and overlap results
    # ── Period / dateperiod range filters ──────────────────────────────────
    reset_document_list_state
    # filters period fields by point containment via __contains
    with_temp_doctype("listperiodcontains") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype":"#{doctype}","domain":"#{domain}","fields":{"tenure":{"type":"period","filters":["interval"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tenure":{"start":"2026-01-01T00:00:00Z","end":"2026-02-01T00:00:00Z"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tenure":{"start":"2025-06-01T00:00:00Z","end":"2025-09-01T00:00:00Z"}}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"tenure__contains" => JSON::Any.new("2026-01-15T00:00:00Z")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(1)
      r.items[0].content["tenure"]["start"].as_s.should eq("2026-01-01T00:00:00Z")
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # filters period fields by overlap via __overlaps
    with_temp_doctype("listperiodoverlaps") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype":"#{doctype}","domain":"#{domain}","fields":{"tenure":{"type":"period","filters":["interval"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tenure":{"start":"2026-01-01T00:00:00Z","end":"2026-02-01T00:00:00Z"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tenure":{"start":"2025-06-01T00:00:00Z","end":"2025-09-01T00:00:00Z"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tenure":{"start":"2026-03-01T00:00:00Z","end":"2026-04-01T00:00:00Z"}}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"tenure__overlaps" => JSON.parse(%(["2026-01-15T00:00:00Z","2026-03-15T00:00:00Z"]))}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(2)
      starts = r.items.map(&.content.["tenure"].["start"].as_s)
      starts.sort.should eq(["2026-01-01T00:00:00Z", "2026-03-01T00:00:00Z"])
    end

    # filters array fields by element overlap via __overlaps
    reset_document_list_state
    with_temp_doctype("listarrayoverlaps") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype":"#{doctype}","domain":"#{domain}","fields":{"tags":{"type":"array","items":{"type":"string"},"filters":["membership"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tags":["eng","misc"]}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"tags":["sales"]}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({}), Facet::RBAC::AuthContext.system))

      # Regression: PostgreSQL provides no jsonb `&&` overlap operator, so
      # this filter must compile to per-element `?` tests and actually run.
      list = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"tags__overlaps" => JSON.parse(%(["eng", "design"]))},
        auth_context: Facet::RBAC::AuthContext.system
      )
      list.should be_a(Facet::Document::List::Result)
      result = list.as(Facet::Document::List::Result)
      result.items.size.should eq(1)
      result.items[0].content["tags"][0].as_s.should eq("eng")
    end

    # filters dateperiod fields by point containment
    reset_document_list_state
    with_temp_doctype("listdateperiod") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype":"#{doctype}","domain":"#{domain}","fields":{"calendar":{"type":"dateperiod","filters":["interval"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))

      # Inclusive bounds — Jan 1..Jan 31 includes Jan 31.
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"calendar":{"start":"2026-01-01","end":"2026-01-31"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"calendar":{"start":"2026-03-01","end":"2026-03-31"}}), Facet::RBAC::AuthContext.system))

      # Query on 2026-01-31 — should match the Jan range only (inclusive).
      list = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"calendar__contains" => JSON::Any.new("2026-01-31")},
        auth_context: Facet::RBAC::AuthContext.system
      )
      list.should be_a(Facet::Document::List::Result)
      result = list.as(Facet::Document::List::Result)
      result.items.size.should eq(1)
      result.items[0].content["calendar"]["start"].as_s.should eq("2026-01-01")
    end

    # filters by created_at with a relative date
    # ── System-column filters (id, created_at, updated_at) ────────────────
    #
    # Unlike doctype `fields` filters (which go through `FilterSet` against
    # `content->>'field'`), these target the `projections` table columns
    # directly. They are useful for listing UIs that expose the table's
    # `created_at`/`updated_at` columns and let users filter on them.
    reset_document_list_state
    with_temp_doctype("listrelativedt") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      alice = Facet::Document::Create.call(db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system)
      expect_create_success(alice)
      alice_id = alice.as(Facet::Document::Create::Result).projection.id
      db.exec("UPDATE projections SET created_at = now() - interval '2 days' WHERE id = $1", alice_id)
      bob = Facet::Document::Create.call(db, domain, doctype, %({"name": "Bob"}), Facet::RBAC::AuthContext.system)
      expect_create_success(bob)

      # `-1d` covers the last 24 hours: only Bob, created now.
      list = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"created_at__gte" => JSON::Any.new("-1d")},
        auth_context: Facet::RBAC::AuthContext.system
      )
      list.as(Facet::Document::List::Result).items.map(&.content["name"].as_s).should eq(["Bob"])

      # `-3d` covers both rows.
      wide = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"created_at__gte" => JSON::Any.new("-3d")},
        auth_context: Facet::RBAC::AuthContext.system
      )
      wide.as(Facet::Document::List::Result).items.size.should eq(2)
    end

    # filters a date field with a relative date truncated to the day
    reset_document_list_state
    with_temp_doctype("listrelativedate") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "due": {"type": "date", "filters": ["comparison"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      yesterday = (Time.utc - 1.day).to_s("%F")
      last_year = (Time.utc - 1.year).to_s("%F")
      [{"Alice", last_year}, {"Bob", yesterday}].each do |(name, due)|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "#{name}", "due": "#{due}"}), Facet::RBAC::AuthContext.system))
      end

      # `-1d` truncates to yesterday's calendar day: only Bob.
      list = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"due__gte" => JSON::Any.new("-1d")},
        auth_context: Facet::RBAC::AuthContext.system
      )
      list.as(Facet::Document::List::Result).items.map(&.content["name"].as_s).should eq(["Bob"])
    end

    # refuses a relative time unit on a date field with a 422
    reset_document_list_state
    with_temp_doctype("listrelativedateunit") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"due": {"type": "date", "filters": ["comparison"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      result = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"due__gte" => JSON::Any.new("-2h")},
        auth_context: Facet::RBAC::AuthContext.system
      )
      error = result.as(Facet::ServiceError)
      error.status.should eq(422)
      error.message.should contain("carries a time unit")
    end

    # integer sorts preserve ascending and descending numeric order
    # ── Type-aware ORDER BY on JSONB fields ───────────────────────────────
    #
    # Sorting on a doctype field must respect the field's declared type so
    # that `integer` / `money` fields sort numerically (0, 10, 20, 100)
    # rather than lexicographically ('0', '10', '100', '20'). Cast failures
    # on a malformed stored value must degrade to NULL rather than 500-ing
    # the whole list call.
    reset_document_list_state
    # sorts integer fields numerically rather than lexicographically
    with_temp_doctype("listsortint") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"age": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      [0, 10, 100, 20].each do |n|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"age": #{n}}), Facet::RBAC::AuthContext.system))
      end
      result = Facet::Document::List.call(db, domain, doctype, sort: ["age"], items_per_page: 50, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(4)
      r.items.map(&.content["age"].as_i).should eq([0, 10, 20, 100])
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # sorts integer fields descending numerically
    with_temp_doctype("listsortintdesc") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"age": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      [0, 10, 100, 20].each do |n|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"age": #{n}}), Facet::RBAC::AuthContext.system))
      end
      result = Facet::Document::List.call(db, domain, doctype, sort: ["-age"], items_per_page: 50, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(4)
      r.items.map(&.content["age"].as_i).should eq([100, 20, 10, 0])
    end

    # does not 500 when an integer field holds a non-numeric value in some document
    reset_document_list_state
    with_temp_doctype("listsortintbad") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"age": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      # Two well-formed documents
      r10 = Facet::Document::Create.call(db, domain, doctype, %({"age": 10}), Facet::RBAC::AuthContext.system)
      r20 = Facet::Document::Create.call(db, domain, doctype, %({"age": 20}), Facet::RBAC::AuthContext.system)
      expect_create_success(r10)
      expect_create_success(r20)

      # Inject a document whose `age` violates the doctype type. Bypasses
      # validation by writing a snapshot mutation directly.
      bad_id = "bad#{unique_suffix}"
      Facet::Mutation::Client.snapshot_mutation(
        db, domain, doctype, bad_id,
        content: %({"age": "not-a-number"}),
        meta: %({"schema_version": 1}),
        version: 1
      )

      # Listing sorted by age must not raise; the bad row degrades to NULL
      # and sorts consistently with the column default (NULLS LAST for ASC).
      list = Facet::Document::List.call(
        db, domain, doctype,
        sort: ["age"],
        items_per_page: 50,
        auth_context: Facet::RBAC::AuthContext.system
      )
      list.should be_a(Facet::Document::List::Result)
      result = list.as(Facet::Document::List::Result)
      ids = result.items.map(&.id)
      r10.as(Facet::Document::Create::Result).projection.id.tap do |expected_first|
        ids.should contain(expected_first)
      end
      # Bad row is present (not silently dropped) since it is a valid projection.
      ids.should contain(bad_id)
    end

    # sorts money fields numerically rather than lexicographically
    reset_document_list_state
    with_temp_doctype("listsortmoney") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"price": {"type": "money", "currency": "USD"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      # Numeric values: 5, 12, 100, 25 — lexicographically these would
      # sort as 100, 12, 25, 5.
      [5, 12, 100, 25].each do |n|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": #{money_json(n.to_s, "USD")}}), Facet::RBAC::AuthContext.system))
      end

      list = Facet::Document::List.call(
        db, domain, doctype,
        sort: ["price"],
        items_per_page: 50,
        auth_context: Facet::RBAC::AuthContext.system
      )
      list.should be_a(Facet::Document::List::Result)
      result = list.as(Facet::Document::List::Result)
      prices = result.items.map(&.content.["price"].["value"].as_s.to_f)
      prices.should eq([5.0, 12.0, 25.0, 100.0])
    end

    # answers 422 unsortable_field for a non-scalar field (object)
    reset_document_list_state
    with_temp_doctype("listsortobj") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"profile": {"type": "object"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      2.times do |i|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"profile": {"k": #{i}}}), Facet::RBAC::AuthContext.system))
      end

      # Sorting by an `object` field is meaningless; the request is refused
      # instead of silently dropping the column (B-158).
      list = Facet::Document::List.call(
        db, domain, doctype,
        sort: ["profile"],
        items_per_page: 50,
        auth_context: Facet::RBAC::AuthContext.system
      )
      err = list.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should eq("Field 'profile' of type 'object' is not sortable")
      detail = err.details.not_nil!.first
      detail.code.should eq("unsortable_field")
      detail.field.should eq("profile")
    end

    # system and tied sorts preserve row order and page totals
    reset_document_list_state
    # sorts on the system columns id, created_at, and updated_at
    with_temp_doctype("listsortsys") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      created = ["a", "b", "c"].map do |name|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "#{name}"}), Facet::RBAC::AuthContext.system)).projection.id
      end

      by_id = Facet::Document::List.call(db, domain, doctype, sort: ["id"], items_per_page: 50, auth_context: Facet::RBAC::AuthContext.system)
      by_id.class.name.should eq("Facet::Document::List::Result")
      by_id.as(Facet::Document::List::Result).items.map(&.id).should eq(created)

      by_created = Facet::Document::List.call(db, domain, doctype, sort: ["created_at"], items_per_page: 50, auth_context: Facet::RBAC::AuthContext.system)
      by_created.class.name.should eq("Facet::Document::List::Result")
      by_created.as(Facet::Document::List::Result).items.map(&.id).should eq(created)

      by_updated = Facet::Document::List.call(db, domain, doctype, sort: ["-updated_at"], items_per_page: 50, auth_context: Facet::RBAC::AuthContext.system)
      by_updated.class.name.should eq("Facet::Document::List::Result")
      by_updated.as(Facet::Document::List::Result).items.map(&.id).should eq(created.reverse)
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # keeps offset paging stable when every sort key ties (id tie-breaker)
    with_temp_doctype("listsorttie") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      ids = (1..5).map do
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "same"}), Facet::RBAC::AuthContext.system)).projection.id
      end
      collected = [] of String

      page1 = Facet::Document::List.call(db, domain, doctype, sort: ["name"], page: 1, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p1 = page1.as(Facet::Document::List::Result)
      page1.class.name.should eq("Facet::Document::List::Result")
      p1.items.size.should eq(2)
      p1.total.should eq(5)
      p1.more.should be_false
      p1.has_next_page.should be_true
      collected.concat(p1.items.map(&.id))

      page2 = Facet::Document::List.call(db, domain, doctype, sort: ["name"], page: 2, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p2 = page2.as(Facet::Document::List::Result)
      page2.class.name.should eq("Facet::Document::List::Result")
      p2.items.size.should eq(2)
      p2.total.should eq(3)
      p2.more.should be_false
      p2.has_next_page.should be_true
      collected.concat(p2.items.map(&.id))

      page3 = Facet::Document::List.call(db, domain, doctype, sort: ["name"], page: 3, items_per_page: 2, auth_context: Facet::RBAC::AuthContext.system)
      p3 = page3.as(Facet::Document::List::Result)
      page3.class.name.should eq("Facet::Document::List::Result")
      p3.items.size.should eq(1)
      p3.total.should eq(1)
      p3.more.should be_false
      p3.has_next_page.should be_false
      collected.concat(p3.items.map(&.id))

      collected.size.should eq(5)
      collected.uniq.size.should eq(5)
      collected.sort.join(",").should eq(ids.sort.join(","))
    end

    # builds the order clause with the id tie-breaker
    reset_document_list_state
    with_temp_doctype("listsortclause") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "age": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))
      defn = Facet::Doctype::DefinitionStore.fetch!(db, "#{domain}.#{doctype}").as(Facet::Doctype::DoctypeDefinition)

      # A field sort ends with the id tie-breaker — the type-appropriate
      # expression first, then the stable row id.
      Facet::Document::List.build_order_clause(["-name"], defn).should eq("content->>'name' DESC, id ASC")
      Facet::Document::List.build_order_clause(["age"], defn).should eq("jsonb_as_numeric(content->'age') ASC, id ASC")
      # An id entry the caller authored is left where it stands, never doubled.
      Facet::Document::List.build_order_clause(["name", "id"], defn).should eq("content->>'name' ASC, id ASC")
      Facet::Document::List.build_order_clause(["-id"], defn).should eq("id DESC")
      # An empty sort keeps the bare default.
      Facet::Document::List.build_order_clause([] of String, defn).should eq("id ASC")
    end

    # explicit two-field search preserves matching and suffixed-key errors
    # ── Search filter (search % → ILIKE) ──────────────────────────────────
    reset_document_list_state
    # matches by search on a doctype with an explicit search template (bare search key; suffixed keys answer 422)
    with_temp_doctype("listsearcharr") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "search": "{{ name }} {{ domain_name }}", "fields": {"name": {"type": "string"}, "domain_name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      acme = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Acme Corp", "domain_name": "acme.com"}))).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Globex Inc", "domain_name": "globex.com"})))

      result = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("acm")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(1)
      r.items.first.id.should eq(acme.id)
      r.items.first.content["name"].as_s.should eq("Acme Corp")

      suffixed = Facet::Document::List.call(db, domain, doctype, filters: {"search__eq" => JSON::Any.new("acm")}, auth_context: Facet::RBAC::AuthContext.system)
      suffixed.class.name.should eq("Facet::ServiceError")
      suffixed.as(Facet::ServiceError).status.should eq(422)
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # matches a full domain value (e.g. acme.com) via the search column
    with_temp_doctype("listsearchdomain") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "search": "{{ name }} {{ domain_name }}", "fields": {"name": {"type": "string"}, "domain_name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      acme = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Acme Corp", "domain_name": "acme.com"}))).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Globex Inc", "domain_name": "globex.com"})))

      result = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("acme.com")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(1)
      r.items.first.id.should eq(acme.id)
      r.items.first.content["name"].as_s.should eq("Acme Corp")

      suffixed = Facet::Document::List.call(db, domain, doctype, filters: {"search__match" => JSON::Any.new("acme.com")}, auth_context: Facet::RBAC::AuthContext.system)
      suffixed.class.name.should eq("Facet::ServiceError")
      suffixed.as(Facet::ServiceError).status.should eq(422)
    end

    # falls back to id and display_name matching on a doctype with no search template (B-115)
    reset_document_list_state
    with_temp_doctype("listsearchfallback") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "display_name": "{{ name }}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      acme = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Acme Corp"}), Facet::RBAC::AuthContext.system)).projection

      by_name = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("acm")}, auth_context: Facet::RBAC::AuthContext.system)
      n = by_name.as(Facet::Document::List::Result)
      by_name.class.name.should eq("Facet::Document::List::Result")
      n.items.size.should eq(1)
      n.items.first.id.should eq(acme.id)
      n.items.first.content["name"].as_s.should eq("Acme Corp")

      by_id = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new(acme.id[-8..])}, auth_context: Facet::RBAC::AuthContext.system)
      i = by_id.as(Facet::Document::List::Result)
      by_id.class.name.should eq("Facet::Document::List::Result")
      i.items.size.should eq(1)
      i.items.first.id.should eq(acme.id)
      i.items.first.content["name"].as_s.should eq("Acme Corp")

      empty = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("initech")}, auth_context: Facet::RBAC::AuthContext.system)
      e = empty.as(Facet::Document::List::Result)
      empty.class.name.should eq("Facet::Document::List::Result")
      e.items.size.should eq(0)

      by_id_match = Facet::Document::List.call(db, domain, doctype, filters: {"id__match" => JSON::Any.new(acme.id[-8..])}, auth_context: Facet::RBAC::AuthContext.system)
      m = by_id_match.as(Facet::Document::List::Result)
      by_id_match.class.name.should eq("Facet::Document::List::Result")
      m.items.size.should eq(1)
      m.items.first.id.should eq(acme.id)
      m.items.first.content["name"].as_s.should eq("Acme Corp")
    end

    # matches accented display names on a doctype with no search template (B-115)
    reset_document_list_state
    with_temp_doctype("listsearchaccent") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "display_name": "{{ name }}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      creme = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Crème café"}), Facet::RBAC::AuthContext.system)).projection

      by_creme = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("creme")}, auth_context: Facet::RBAC::AuthContext.system)
      c = by_creme.as(Facet::Document::List::Result)
      by_creme.class.name.should eq("Facet::Document::List::Result")
      c.items.size.should eq(1)
      c.items.first.id.should eq(creme.id)
      c.items.first.content["name"].as_s.should eq("Crème café")

      by_cafe = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("cafe")}, auth_context: Facet::RBAC::AuthContext.system)
      f = by_cafe.as(Facet::Document::List::Result)
      by_cafe.class.name.should eq("Facet::Document::List::Result")
      f.items.size.should eq(1)
      f.items.first.id.should eq(creme.id)
      f.items.first.content["name"].as_s.should eq("Crème café")

      by_accented = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("café")}, auth_context: Facet::RBAC::AuthContext.system)
      a = by_accented.as(Facet::Document::List::Result)
      by_accented.class.name.should eq("Facet::Document::List::Result")
      a.items.size.should eq(1)
      a.items.first.id.should eq(creme.id)
      a.items.first.content["name"].as_s.should eq("Crème café")

      by_id = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new(creme.id[-8..])}, auth_context: Facet::RBAC::AuthContext.system)
      i = by_id.as(Facet::Document::List::Result)
      by_id.class.name.should eq("Facet::Document::List::Result")
      i.items.size.should eq(1)
      i.items.first.id.should eq(creme.id)
      i.items.first.content["name"].as_s.should eq("Crème café")
    end

    # matches sub-3-character search terms
    reset_document_list_state
    with_temp_doctype("listsearchshort") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "search": "{{ name }}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      acme = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Acme Corp"}))).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Bob"})))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("ac")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(1)
      r.items.first.id.should eq(acme.id)
      r.items.first.content["name"].as_s.should eq("Acme Corp")
    end

    # folds the search term — an unaccented term finds an accented document
    reset_document_list_state
    with_temp_doctype("listsearchaccent") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "search": "{{ name }}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      garcia = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "García"}))).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Globex Inc"})))

      folded = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("garcia")}, auth_context: Facet::RBAC::AuthContext.system)
      f = folded.as(Facet::Document::List::Result)
      folded.class.name.should eq("Facet::Document::List::Result")
      f.items.size.should eq(1)
      f.items.first.id.should eq(garcia.id)
      f.items.first.content["name"].as_s.should eq("García")

      accented = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("García")}, auth_context: Facet::RBAC::AuthContext.system)
      a = accented.as(Facet::Document::List::Result)
      accented.class.name.should eq("Facet::Document::List::Result")
      a.items.size.should eq(1)
      a.items.first.id.should eq(garcia.id)
      a.items.first.content["name"].as_s.should eq("García")
    end

    # answers 422 for suffixed search filter keys (search__eq, search__starts_with)
    reset_document_list_state
    with_temp_doctype("listsearchsuffix") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "search": "{{ name }}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "García"})))

      by_eq = Facet::Document::List.call(db, domain, doctype, filters: {"search__eq" => JSON::Any.new("garcia")}, auth_context: Facet::RBAC::AuthContext.system)
      by_eq.class.name.should eq("Facet::ServiceError")
      eq_error = by_eq.as(Facet::ServiceError)
      eq_error.status.should eq(422)
      eq_error.details.try(&.first?).try(&.code).should eq("unsupported_filter_operator")

      by_start = Facet::Document::List.call(db, domain, doctype, filters: {"search__starts_with" => JSON::Any.new("garcia")}, auth_context: Facet::RBAC::AuthContext.system)
      by_start.class.name.should eq("Facet::ServiceError")
      start_error = by_start.as(Facet::ServiceError)
      start_error.status.should eq(422)
      start_error.details.try(&.first?).try(&.code).should eq("unsupported_filter_operator")
    end

    # escapes LIKE wildcards in search terms
    reset_document_list_state
    with_temp_doctype("listsearchescape") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "search": "{{ name }}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      funded = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "100% funded"}))).projection
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "Acme Corp"})))
      result = Facet::Document::List.call(db, domain, doctype, filters: {"search" => JSON::Any.new("100%")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.items.size.should eq(1)
      r.items.first.id.should eq(funded.id)
      r.items.first.content["name"].as_s.should eq("100% funded")
    end

    # aggregate:sum totals an integer field and emits the value as a JSON number
    # ── aggregate: field aggregates (sum / avg / min / max) ────────
    #
    # A field aggregate computes over the FULL filtered set — no page cap,
    # no ORDER BY (unlike `aggregate=count`, which caps at 1000 for UI
    # paging UX). The response is an `AggregateResult`: `value` is the
    # aggregate payload (JSON number for `integer` / `duration`, a
    # `{ticker => decimal-string}` bag for `money`) and `count` is the
    # contributing-row count from the same statement. Validation failures
    # surface as 422 before any SQL runs; a hidden field surfaces as 403.
    reset_document_list_state
    with_temp_doctype("suminteger") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}, "name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 10, "name": "a"}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 25, "name": "b"}), Facet::RBAC::AuthContext.system))
      # A row without the field matches the filter set but contributes
      # nothing to the SUM; COUNT(*) still includes it.
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "no-qty"}), Facet::RBAC::AuthContext.system))

      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "qty")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(35)
      r.count.should eq(3)
    end

    # aggregate:sum totals a duration field as integer seconds
    reset_document_list_state
    with_temp_doctype("sumduration") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"elapsed": {"type": "duration"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"elapsed": 90}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"elapsed": 30}), Facet::RBAC::AuthContext.system))

      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "elapsed")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(120)
      r.count.should eq(2)
    end

    # money aggregates preserve currency bags, empty sets, and field errors
    reset_document_list_state
    # aggregate:sum over a money field returns one bag entry per currency, never a cross-currency total
    with_temp_doctype("summoney") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"price": {"type": "money"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": {"value": "10.50", "currency": "USD"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": {"value": "100.00", "currency": "USD"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": {"value": "99.95", "currency": "EUR"}}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "price")
      r = result.as(Facet::Document::List::AggregateResult)
      result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      bag = r.value.as_h
      bag.size.should eq(2)
      bag["USD"].raw.class.name.should eq("String")
      bag["EUR"].raw.class.name.should eq("String")
      bag["USD"].as_s.should eq("110.50")
      bag["EUR"].as_s.should eq("99.95")
      r.count.should eq(3)
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    register_seed_currencies

    # aggregate:sum over an empty money result set returns an empty bag
    with_temp_doctype("sumemptymoney") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"price": {"type": "money"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "price")
      r = result.as(Facet::Document::List::AggregateResult)
      result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      r.value.as_h.should be_empty
      r.count.should eq(0)
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    register_seed_currencies

    # aggregate:sum rejects dotted field paths — top-level fields only
    with_temp_doctype("sumdotted") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"price": {"type": "money"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "price.value")
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("top-level")
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil
    register_seed_currencies

    # aggregate:max over a money field returns the per-currency maximum bag
    with_temp_doctype("aggmaxmoney") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"price": {"type": "money"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": {"value": "10.50", "currency": "USD"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": {"value": "100.00", "currency": "USD"}}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"price": {"value": "99.95", "currency": "EUR"}}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "max", field: "price")
      r = result.as(Facet::Document::List::AggregateResult)
      result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      bag = r.value.as_h
      bag.size.should eq(2)
      bag["USD"].raw.class.name.should eq("String")
      bag["EUR"].raw.class.name.should eq("String")
      bag["USD"].as_s.should eq("100.00")
      bag["EUR"].as_s.should eq("99.95")
      r.count.should eq(3)
    end

    # aggregate:sum honours the total — page and items are ignored and there is no 1000-row cap
    reset_document_list_state
    with_temp_doctype("sumnocap") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      # 1001 rows × 2 = 2002 — beyond the count cap. The sum must cover
      # every matching row; runaway cost is bounded by the global
      # statement_timeout, not a row cap.
      1001.times do
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 2}), Facet::RBAC::AuthContext.system))
      end

      result = Facet::Document::List.call(db, domain, doctype, page: 3, items_per_page: 5, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "qty")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(2002)
      r.count.should eq(1001)
    end

    # aggregate:sum applies filters the same as a normal list
    reset_document_list_state
    with_temp_doctype("sumfilter") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}, "status": {"type": "string", "filters": ["equality"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      2.times do
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 5, "status": "active"}), Facet::RBAC::AuthContext.system))
      end
      2.times do
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 7, "status": "inactive"}), Facet::RBAC::AuthContext.system))
      end

      result = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"status__eq" => JSON::Any.new("active")},
        auth_context: Facet::RBAC::AuthContext.system,
        aggregate: "sum", field: "qty",
      )
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(10)
      r.count.should eq(2)
    end

    # aggregate:sum over an empty numeric result set returns value 0, not null
    reset_document_list_state
    with_temp_doctype("sumemptynum") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "qty")
      r = result.as(Facet::Document::List::AggregateResult)
      result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      r.value.raw.class.name.should eq("Int64")
      r.value.as_i64?.should eq(0)
      r.count.should eq(0)
    end

    # aggregate:sum requires a field parameter
    reset_document_list_state
    with_temp_doctype("sumnofield") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum")
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("field")
    end

    # aggregate:sum returns 422 for an unknown field
    reset_document_list_state
    with_temp_doctype("sumunknown") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "nope")
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(422)
      err.message.should contain("Unknown field")
    end

    # aggregate:avg returns a JSON number for an integral average
    reset_document_list_state
    with_temp_doctype("avgintegral") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 10}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 20}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "avg", field: "qty")
      r = result.as(Facet::Document::List::AggregateResult)
      result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      r.value.raw.class.name.should eq("Int64")
      r.value.as_i64?.should eq(15)
      r.count.should eq(2)
    end

    # aggregate:avg emits the exact PG decimal for a fractional average
    reset_document_list_state
    with_temp_doctype("avgfraction") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 10}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 25}), Facet::RBAC::AuthContext.system))
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "avg", field: "qty")
      r = result.as(Facet::Document::List::AggregateResult)
      result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      r.value.raw.class.name.should eq("String")
      r.value.as_s.should eq("17.5000000000000000")
      r.count.should eq(2)
    end

    # aggregate:min and aggregate:max return the boundary values as JSON numbers
    reset_document_list_state
    with_temp_doctype("minmaxnum") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      {10, 25, 17}.each do |qty|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": #{qty}}), Facet::RBAC::AuthContext.system))
      end

      min_result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "min", field: "qty")
      min_r = min_result.as(Facet::Document::List::AggregateResult)
      min_result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      min_r.value.raw.class.name.should eq("Int64")
      min_r.value.as_i64?.should eq(10)
      min_r.count.should eq(3)

      max_result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "max", field: "qty")
      max_r = max_result.as(Facet::Document::List::AggregateResult)
      max_result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      max_r.value.raw.class.name.should eq("Int64")
      max_r.value.as_i64?.should eq(25)
      max_r.count.should eq(3)
    end

    # aggregate:avg/min/max over an empty result set return value null
    reset_document_list_state
    with_temp_doctype("aggemptynull") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))

      sum_result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "qty")
      sum_r = sum_result.as(Facet::Document::List::AggregateResult)
      sum_result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
      sum_r.value.raw.class.name.should eq("Int64")
      sum_r.value.as_i64?.should eq(0)
      sum_r.count.should eq(0)

      {"avg", "min", "max"}.each do |aggregate|
        result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: aggregate, field: "qty")
        r = result.as(Facet::Document::List::AggregateResult)
        result.class.name.should eq("Facet::Document::List::Aggregate::AggregateResult")
        r.value.raw.should be_nil
        r.count.should eq(0)
      end
    end

    # field aggregates require a field parameter with the aggregate named in the error
    reset_document_list_state
    with_temp_doctype("aggmfield") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      {"sum", "avg", "min", "max"}.each do |aggregate|
        result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: aggregate)
        err = result.as(Facet::ServiceError)
        result.class.name.should eq("Facet::ServiceError")
        err.status.should eq(422)
        err.message.should contain("aggregate=#{aggregate} requires a field parameter")
      end
    end

    # field without a field aggregate answers 422
    # The mirror gate (B-358): `field` requires a field aggregate, not `count`.
    reset_document_list_state
    with_temp_doctype("aggorphanfield") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      [nil, "count"].each do |aggregate|
        result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: aggregate, field: "qty")
        err = result.as(Facet::ServiceError)
        result.class.name.should eq("Facet::ServiceError")
        err.status.should eq(422)
        err.message.should contain("field=qty requires an aggregate parameter")
      end
    end

    # aggregate:sum rejects non-numeric field types
    reset_document_list_state
    with_temp_doctype("sumbadtype") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "active": {"type": "boolean"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      # A `string` field is not numeric even when every stored value looks
      # like a number — the declared type decides, not the runtime JSON.
      {"name", "active"}.each do |field|
        result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: field)
        result.should be_a(Facet::ServiceError)
        err = result.as(Facet::ServiceError)
        err.status.should eq(422)
        err.message.should contain("not a numeric field")
      end
    end

    # aggregate:sum answers 403 for a caller with no read access
    reset_document_list_state
    with_temp_doctype("sumscoped") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      3.times do
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 10}), Facet::RBAC::AuthContext.system))
      end

      # A caller with no read permission on the doctype at all is denied
      # the resource class before any SQL runs — the same gate state the
      # write side answers 403 for. A caller that holds a read grant gets
      # the scope-narrowed sum instead.
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.denied, aggregate: "sum", field: "qty")
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
    end

    # hidden aggregate fields fail before pair and type validation
    # ── field aggregates — RBAC field-tag guard ───────────────
    #
    # An aggregate returns no rows, so the read mask cannot protect a field
    # tagged with `view`. The guard fails closed at validation time: a
    # `field` whose view tags are not covered by the caller's
    # `visible_tags` gets 403 before any SQL runs. System / preview
    # principals and wildcard-tag roles bypass, mirroring the read mask
    # (`RBAC::ReadEnforcer.field_visible?` — one predicate serves both
    # paths).
    # Field visibility runs before the pair-consistency check: a field the
    # caller cannot see answers 403 even when the request also omits the
    # aggregate, so a 422 never names a role-invisible field.
    reset_document_list_state
    # orphan field answers 403, not 422, when the field is not visible
    with_temp_doctype("aggorphantag") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      ctx = sum_tagged_caller(domain, doctype, ["default"])

      nil_aggregate = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: nil, field: "salary")
      nil_error = nil_aggregate.as(Facet::ServiceError)
      nil_aggregate.class.name.should eq("Facet::ServiceError")
      nil_error.status.should eq(403)
      nil_error.message.should contain("not visible")
      nil_error.message.should_not contain("requires an aggregate parameter")

      count_aggregate = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "count", field: "salary")
      count_error = count_aggregate.as(Facet::ServiceError)
      count_aggregate.class.name.should eq("Facet::ServiceError")
      count_error.status.should eq(403)
      count_error.message.should contain("not visible")
      count_error.message.should_not contain("requires an aggregate parameter")
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # aggregate:sum returns 403 when the field's view tags are not covered by the caller
    with_temp_doctype("sumtag403") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      2.times do
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 100}), Facet::RBAC::AuthContext.system))
      end
      ctx = sum_tagged_caller(domain, doctype, ["default"])
      result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "sum", field: "salary")
      err = result.as(Facet::ServiceError)
      result.class.name.should eq("Facet::ServiceError")
      err.status.should eq(403)
      err.message.should contain("not visible")
      err.message.should_not contain("integer")
    end

    # answers 403 for a filter on a field the active role cannot see (S4)
    # ── Field visibility on filters and sorts (S4) ──────────────────────
    #
    # The read mask hides a tagged field, but a filter or a sort on it still
    # answers questions about its values (row count, pagination total, row
    # order). Both gates answer the same 403 as the aggregate field gate.
    reset_document_list_state
    with_temp_doctype("listfiltvis") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "salary": {"type": "integer", "filters": ["comparison"], "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "a", "salary": 10}), Facet::RBAC::AuthContext.system))

      ctx = sum_tagged_caller(domain, doctype, ["default"])
      result = Facet::Document::List.call(db, domain, doctype,
        filters: {"salary__gt" => JSON::Any.new("5")}, auth_context: ctx)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
      err.message.should contain("not visible")
      err.message.should eq("field 'salary' is not visible to the active role")
    end

    # answers 403 for a sort on a field the active role cannot see (S4)
    reset_document_list_state
    with_temp_doctype("listsortvis") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}, "salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "a", "salary": 10}), Facet::RBAC::AuthContext.system))

      ctx = sum_tagged_caller(domain, doctype, ["default"])
      result = Facet::Document::List.call(db, domain, doctype, sort: ["-salary"], auth_context: ctx)
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
      err.message.should eq("field 'salary' is not visible to the active role")
      # The type contract never leaks through the denial.
      err.message.should_not contain("sortable")
    end

    # keeps filtering and sorting a field the active role can see (S4)
    reset_document_list_state
    with_temp_doctype("listsortvisok") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "filters": ["comparison"], "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))
      [10, 30, 20].each do |n|
        expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": #{n}}), Facet::RBAC::AuthContext.system))
      end

      ctx = sum_tagged_caller(domain, doctype, ["default", "confidential"])
      result = Facet::Document::List.call(db, domain, doctype,
        filters: {"salary__gt" => JSON::Any.new("15")}, sort: ["salary"], auth_context: ctx)
      result.should be_a(Facet::Document::List::Result)
      values = result.as(Facet::Document::List::Result).items.map(&.content.["salary"].as_i64)
      values.should eq([20_i64, 30_i64])
    end

    # aggregate:count answers 403 for a filter on a hidden field (S4)
    reset_document_list_state
    with_temp_doctype("listcountvis") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "filters": ["comparison"], "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 99}), Facet::RBAC::AuthContext.system))

      ctx = sum_tagged_caller(domain, doctype, ["default"])
      result = Facet::Document::List.call(db, domain, doctype,
        filters: {"salary__gt" => JSON::Any.new("5")}, auth_context: ctx, aggregate: "count")
      err = result.as(Facet::ServiceError)
      err.status.should eq(403)
      err.message.should contain("not visible")
    end

    # aggregate:sum lets the system principal sum a view-tagged field
    reset_document_list_state
    with_temp_doctype("sumtagsys") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 40}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 60}), Facet::RBAC::AuthContext.system))

      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, aggregate: "sum", field: "salary")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(100)
      r.count.should eq(2)
    end

    # aggregate:sum lets a wildcard-tag role sum a view-tagged field
    reset_document_list_state
    with_temp_doctype("sumtagwild") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 40}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 60}), Facet::RBAC::AuthContext.system))

      ctx = sum_tagged_caller(domain, doctype, ["*"])
      result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "sum", field: "salary")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(100)
      r.count.should eq(2)
    end

    # aggregate:sum lets a caller whose tags cover the field's view sum it
    reset_document_list_state
    with_temp_doctype("sumtagcover") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 40}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 60}), Facet::RBAC::AuthContext.system))

      ctx = sum_tagged_caller(domain, doctype, ["default", "confidential"])
      result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "sum", field: "salary")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(100)
      r.count.should eq(2)
    end

    # aggregate:sum treats a field with no view declaration as visible to the default tags
    reset_document_list_state
    with_temp_doctype("sumtagnone") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 7}), Facet::RBAC::AuthContext.system))

      ctx = sum_tagged_caller(domain, doctype, ["default"])
      result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "sum", field: "qty")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(7)
      r.count.should eq(1)
    end

    # aggregate:sum lets a preview principal sum a view-tagged field
    reset_document_list_state
    with_temp_doctype("sumtagprev") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"salary": {"type": "integer", "tags": ["confidential"]}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 40}), Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"salary": 60}), Facet::RBAC::AuthContext.system))

      # The preview capability is domain-scoped and sees every field of
      # the draft — same as the read mask.
      ctx = Facet::RBAC::AuthContext.preview("preview_account", domain)
      result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "sum", field: "salary")
      result.should be_a(Facet::Document::List::AggregateResult)
      r = result.as(Facet::Document::List::AggregateResult)
      r.value.as_i64?.should eq(100)
      r.count.should eq(2)
    end

    # aggregate over a no-grant caller answers 403 for every field alike
    # ── field aggregates — no-grant caller ──────────────
    #
    # A caller with no read permission on the doctype at all is denied the
    # resource class: the list and every aggregate answer 403 before any
    # field inspection (`ReadEnforcer.list_denied?`). One uniform answer
    # per caller keeps the schema enumeration channel closed — no field
    # ever produces a distinguishing 403 (tagged) / 422 (unknown) / 200
    # (visible) triple, because no field-level code runs at all.
    reset_document_list_state
    with_temp_doctype("aggnogrant") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"qty": {"type": "integer"}, "secret_qty": {"type": "integer", "tags": ["confidential"]}, "price": {"type": "money"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"qty": 5, "secret_qty": 9, "price": {"value": "1.00", "currency": "USD"}}), Facet::RBAC::AuthContext.system))

      ctx = agg_no_grant_caller

      # Parity with the plain list: the same caller is denied the class.
      list_result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx)
      list_result.should be_a(Facet::ServiceError)
      list_result.as(Facet::ServiceError).status.should eq(403)

      # Declared untagged, declared tagged, undeclared, and money — every
      # `sum` answers the identical 403. Never a 422, and never the money
      # bag: the class-level check runs before any field validation or
      # field-definition read.
      {"qty", "secret_qty", "ghost", "price"}.each do |field|
        result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: "sum", field: field)
        result.should be_a(Facet::ServiceError)
        result.as(Facet::ServiceError).status.should eq(403)
      end

      # `avg` / `min` / `max` answer the same uniform 403 for every field
      # name alike.
      {"avg", "min", "max"}.each do |aggregate|
        {"qty", "secret_qty", "ghost", "price"}.each do |field|
          result = Facet::Document::List.call(db, domain, doctype, auth_context: ctx, aggregate: aggregate, field: field)
          result.should be_a(Facet::ServiceError)
          result.as(Facet::ServiceError).status.should eq(403)
        end
      end
    end

    # trash listings preserve live rows, tombstones, and deleted-at filters
    # ── include_deleted (trash listing) ─────────────────────────────────
    reset_document_list_state
    # include_deleted:false returns only live rows
    with_temp_doctype("deletedoff") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "live"}), Facet::RBAC::AuthContext.system))
      gone = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "gone"}), Facet::RBAC::AuthContext.system))
      Facet::Document::Delete.call(db, domain, doctype, gone.projection.id, Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Delete::Result)
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, include_deleted: false)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.total.should eq(1)
      r.items.size.should eq(1)
      r.items.first.content["name"].as_s.should eq("live")
      r.items.first.deleted_at.should be_nil
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # include_deleted:true returns tombstones with their retained payload
    with_temp_doctype("deletedon") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "live"}), Facet::RBAC::AuthContext.system))
      gone = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "gone"}), Facet::RBAC::AuthContext.system))
      Facet::Document::Delete.call(db, domain, doctype, gone.projection.id, Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Delete::Result)
      result = Facet::Document::List.call(db, domain, doctype, auth_context: Facet::RBAC::AuthContext.system, include_deleted: true)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.total.should eq(1)
      r.items.size.should eq(1)
      r.items.first.content["name"].as_s.should eq("gone")
      r.items.first.deleted_at.should_not be_nil
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # include_deleted honours the deleted_at timestamp filter with UTC normalization
    with_temp_doctype("deletedts") do |db, domain, doctype|
      ensure_domain(db, domain)
      schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", schema, Facet::RBAC::AuthContext.system))
      gone = expect_create_success(Facet::Document::Create.call(db, domain, doctype, %({"name": "gone"}), Facet::RBAC::AuthContext.system))
      Facet::Document::Delete.call(db, domain, doctype, gone.projection.id, Facet::RBAC::AuthContext.system).should be_a(Facet::Document::Delete::Result)

      upper = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"deleted_at__lte" => JSON::Any.new("2000-01-01T00:00:00Z")},
        auth_context: Facet::RBAC::AuthContext.system,
        include_deleted: true,
      )
      u = upper.as(Facet::Document::List::Result)
      upper.class.name.should eq("Facet::Document::List::Result")
      u.total.should eq(0)
      u.items.size.should eq(0)

      lower = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"deleted_at__gte" => JSON::Any.new("2000-01-01T02:00:00+02:00")},
        auth_context: Facet::RBAC::AuthContext.system,
        include_deleted: true,
      )
      l = lower.as(Facet::Document::List::Result)
      lower.class.name.should eq("Facet::Document::List::Result")
      l.total.should eq(1)
      l.items.size.should eq(1)
      l.items.first.content["name"].as_s.should eq("gone")
      l.items.first.deleted_at.should_not be_nil
    end

    # withholds a stale-template tombstone label from a restricted trash-list caller
    reset_document_list_state
    with_temp_doctype("listtombstale") do |db, domain, doctype|
      ensure_domain(db, domain)
      qualified = "#{domain}.#{doctype}"
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }} {{ salary }}",
        "fields": {"name": {"type": "string"}, "salary": {"type": "string", "tags": ["payroll"]}}
      })
      Facet::Mutation::Client.create(
        db, "core", "DocType", doc_id: qualified, content: definition,
        meta: %({"parent_id": "#{domain}"}), actioner_id: "system:test",
      )
      Facet::Doctype::DefinitionStore.invalidate(qualified)
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)

      updated = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}, "salary": {"type": "string", "tags": ["payroll"]}}
      })
      db.exec(
        "UPDATE projections SET content = $1::jsonb WHERE domain = 'core' AND doc_type = 'DocType' AND id = $2",
        updated, qualified,
      )
      Facet::Doctype::DefinitionStore.invalidate(qualified)

      role = Facet::RBAC::ActiveRole.new(
        role_id: "list_tomb_label_limited",
        visible_tags: Set{"default"},
        permissions: [Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype])],
      )
      auth = Facet::RBAC::AuthContext.authenticated("alice", role)
      result = Facet::Document::List.call(db, domain, doctype, auth_context: auth, include_deleted: true)
      result.should be_a(Facet::Document::List::Result)
      item = result.as(Facet::Document::List::Result).items.first
      item.id.should eq(doc_id)
      item.display_name.should be_nil
    end

    # keeps a verified tombstone label in the trash list for a restricted caller
    reset_document_list_state
    with_temp_doctype("listtombok") do |db, domain, doctype|
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}, "salary": {"type": "string", "tags": ["payroll"]}}
      })
      expect_create_success(Facet::Document::Create.call(
        db, "core", "DocType", definition, Facet::RBAC::AuthContext.system,
      ))
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice", "salary": "SecretSalary42"}),
        Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)

      role = Facet::RBAC::ActiveRole.new(
        role_id: "list_tomb_label_verified",
        visible_tags: Set{"default"},
        permissions: [Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype])],
      )
      auth = Facet::RBAC::AuthContext.authenticated("alice", role)
      result = Facet::Document::List.call(db, domain, doctype, auth_context: auth, include_deleted: true)
      result.should be_a(Facet::Document::List::Result)
      result.as(Facet::Document::List::Result).items.first.display_name.should eq("Alice")
    end

    # withholds a pruned tombstone label from a restricted trash-list caller
    reset_document_list_state
    with_temp_doctype("listtombpruned") do |db, domain, doctype|
      ensure_domain(db, domain)
      definition = %({
        "doctype": "#{doctype}", "domain": "#{domain}", "schema_version": 1,
        "aggregate_root": true, "display_name": "{{ name }}",
        "fields": {"name": {"type": "string"}}
      })
      expect_create_success(Facet::Document::Create.call(
        db, "core", "DocType", definition, Facet::RBAC::AuthContext.system,
      ))
      created = expect_create_success(Facet::Document::Create.call(
        db, domain, doctype, %({"name": "Alice"}), Facet::RBAC::AuthContext.system,
      ))
      doc_id = created.projection.id
      Facet::Document::Delete.call(
        db, domain, doctype, doc_id, Facet::RBAC::AuthContext.system
      ).should be_a(Facet::Document::Delete::Result)
      db.exec(
        "UPDATE projections SET content = '{}'::jsonb, links = '[]'::jsonb, search = NULL, " \
        "meta = COALESCE(meta, '{}'::jsonb) || '{\"payload_pruned\": true}'::jsonb " \
        "WHERE domain = $1 AND doc_type = $2 AND id = $3",
        domain, doctype, doc_id,
      )

      role = Facet::RBAC::ActiveRole.new(
        role_id: "list_tomb_label_pruned",
        visible_tags: Set{"default"},
        permissions: [Facet::RBAC::Permission.new(action: "read", domain: domain, path: [doctype])],
      )
      auth = Facet::RBAC::AuthContext.authenticated("alice", role)
      result = Facet::Document::List.call(db, domain, doctype, auth_context: auth, include_deleted: true)
      result.should be_a(Facet::Document::List::Result)
      result.as(Facet::Document::List::Result).items.first.display_name.should be_nil
    end

    # parent id filters preserve scoped lists, counts, nesting, and type errors
    # ── reserved parent_id__eq filter ─────────────────────────────────
    #
    # The flat list route's answer to the composition link: an owned
    # child (`member_of`) has no back-reference field, so the parent
    # narrows through the reserved `parent_id__eq` key — the same
    # `meta->>'parent_id'` clause the nested child route drives.
    reset_document_list_state
    # parent_id__eq narrows a child doctype's flat list to one parent's children
    with_temp_doctype("pfchild") do |db, domain, doctype|
      parent_dt = "#{doctype}Box"
      parent_filter_seed_pair(db, domain, parent_dt, doctype)
      p1 = parent_filter_create_parent(db, domain, parent_dt, "M1")
      p2 = parent_filter_create_parent(db, domain, parent_dt, "M2")
      parent_filter_create_child(db, domain, doctype, p1.id, "a")
      parent_filter_create_child(db, domain, doctype, p1.id, "b")
      parent_filter_create_child(db, domain, doctype, p2.id, "c")
      result = Facet::Document::List.call(db, domain, doctype, filters: {"parent_id__eq" => JSON::Any.new(p1.id)}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.total.should eq(2)
      r.items.size.should eq(2)
      r.items.all? { |item| item.meta["parent_id"].as_s == p1.id }.should be_true
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # parent_id__eq accepts a fully qualified reference token
    with_temp_doctype("pfqual") do |db, domain, doctype|
      parent_dt = "#{doctype}Box"
      parent_filter_seed_pair(db, domain, parent_dt, doctype)
      p1 = parent_filter_create_parent(db, domain, parent_dt, "M1")
      parent_filter_create_child(db, domain, doctype, p1.id, "a")
      parent_filter_create_child(db, domain, doctype, p1.id, "b")
      result = Facet::Document::List.call(db, domain, doctype, filters: {"parent_id__eq" => JSON::Any.new("#{domain}.#{parent_dt}.#{p1.id}")}, auth_context: Facet::RBAC::AuthContext.system)
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.total.should eq(2)
      r.items.size.should eq(2)
      r.items.all? { |item| item.meta["parent_id"].as_s == p1.id }.should be_true
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # parent_id__eq applies to aggregate:count
    with_temp_doctype("pfcount") do |db, domain, doctype|
      parent_dt = "#{doctype}Box"
      parent_filter_seed_pair(db, domain, parent_dt, doctype)
      p1 = parent_filter_create_parent(db, domain, parent_dt, "M1")
      p2 = parent_filter_create_parent(db, domain, parent_dt, "M2")
      parent_filter_create_child(db, domain, doctype, p1.id, "a")
      parent_filter_create_child(db, domain, doctype, p2.id, "b")
      result = Facet::Document::List.call(db, domain, doctype, filters: {"parent_id__eq" => JSON::Any.new(p1.id)}, auth_context: Facet::RBAC::AuthContext.system, aggregate: "count")
      r = result.as(Facet::Document::List::Result)
      result.class.name.should eq("Facet::Document::List::Result")
      r.total.should eq(1)
      r.items.should be_empty
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # parent_id__eq folds into a matching nested parent scope and rejects a conflicting one
    with_temp_doctype("pfnested") do |db, domain, doctype|
      parent_dt = "#{doctype}Box"
      parent_filter_seed_pair(db, domain, parent_dt, doctype)
      p1 = parent_filter_create_parent(db, domain, parent_dt, "M1")
      p2 = parent_filter_create_parent(db, domain, parent_dt, "M2")
      parent_filter_create_child(db, domain, doctype, p1.id, "a")

      agree = Facet::Document::List.call(db, domain, doctype, filters: {"parent_id__eq" => JSON::Any.new(p1.id)}, auth_context: Facet::RBAC::AuthContext.system, parent_id: p1.id)
      a = agree.as(Facet::Document::List::Result)
      agree.class.name.should eq("Facet::Document::List::Result")
      a.total.should eq(1)
      a.items.size.should eq(1)
      a.items.all? { |item| item.meta["parent_id"].as_s == p1.id }.should be_true

      conflict = Facet::Document::List.call(db, domain, doctype, filters: {"parent_id__eq" => JSON::Any.new(p2.id)}, auth_context: Facet::RBAC::AuthContext.system, parent_id: p1.id)
      conflict.class.name.should eq("Facet::ServiceError")
      conflict.as(Facet::ServiceError).status.should eq(422)
    end

    db_truncate_mutations
    Facet::Doctype::DefinitionStore.cache.clear
    Facet::Grants::Registry.mark_stale
    Fiber.current.auth_context = nil

    # parent_id__eq rejects a non-string value
    with_temp_doctype("pftype") do |db, domain, doctype|
      parent_dt = "#{doctype}Box"
      parent_filter_seed_pair(db, domain, parent_dt, doctype)
      result = Facet::Document::List.call(db, domain, doctype, filters: {"parent_id__eq" => JSON::Any.new(42)}, auth_context: Facet::RBAC::AuthContext.system)
      result.class.name.should eq("Facet::ServiceError")
      result.as(Facet::ServiceError).status.should eq(422)
    end

    # parent_id__eq rejects a doctype that is not an owned child
    reset_document_list_state
    with_temp_doctype("pfroot") do |db, domain, doctype|
      ensure_domain(db, domain)
      create_schema = %({"doctype": "#{doctype}", "domain": "#{domain}", "fields": {"name": {"type": "string"}}})
      expect_create_success(Facet::Document::Create.call(db, "core", "DocType", create_schema, Facet::RBAC::AuthContext.system))

      result = Facet::Document::List.call(
        db, domain, doctype,
        filters: {"parent_id__eq" => JSON::Any.new("01HX")},
        auth_context: Facet::RBAC::AuthContext.system,
      )
      result.should be_a(Facet::ServiceError)
      err = result.as(Facet::ServiceError)
      err.status.should eq(422)
      err.message.should contain("member_of")
    end

  end
end
