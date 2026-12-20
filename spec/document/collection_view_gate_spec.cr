# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/doctype"
require "../../src/document"
require "../../src/rbac"
require "../../src/mutation/client"
require "json"

# ─────────────────────────────────────────────────────────────────────────────
# Write-path gate for the `core.CollectionView` `config` field
# (`Document::CollectionViewGate`):
#
#   - kanban `mode` outside `{values, custom}` → 422 `config.kanban.mode`
#   - kanban values mode without a `group_by` → 422 `config.kanban.group_by`
#   - kanban values mode with a group_by that cannot serve `eq` → 422
#     naming the field and the missing capability (F10-01: the key is not
#     pruned before validation)
#   - kanban custom mode without lanes → 422 `config.kanban.lanes`
#   - calendar with a discriminator that is not a date field → 422
#   - calendar with a discriminator that serves `gte` + `lte` → saved
#   - a create refuses a calendar discriminator / kanban group_by naming an
#     unknown field (F10-02: a create has no prior state, so an unknown key
#     is a caller mistake)
#   - a create refuses a table / grid column key absent from the parent
#     doctype (F10-02)
#   - a create refuses an unknown grid sort or filter field (F10-02)
#   - an update prunes a stale column / sort / filter key and persists the
#     clean config; `/check` reports the same keys as warnings
#   - the `parent_id` system column and the reserved `parent_id__eq`
#     filter validate on an owned-child doctype only
#   - grid: columns, Σ aggregates, editability (read_only, write_only, and
#     replicated fields never edit), frozen bounds, filters, sort
#   - update touching `config` validates the submitted config
#
# The view is created as a child of a real `core.DocType` row, so the gate
# resolves the parent definition the same way the API does.
# ─────────────────────────────────────────────────────────────────────────────

private def cv_gate_doctype_raw(name : String, fields : Hash(String, JSON::Any)) : JSON::Any
  fields_json = {} of String => JSON::Any
  fields.each { |k, v| fields_json[k] = v }
  JSON::Any.new({
    "doctype"        => JSON::Any.new(name),
    "domain"         => JSON::Any.new("core"),
    "fields"         => JSON::Any.new(fields_json),
    "aggregate_root" => JSON::Any.new(true),
    "search"         => JSON::Any.new("{{ display_name }}"),
    "schema_version" => JSON::Any.new(1),
  }.transform_values &.as(JSON::Any))
end

# A field descriptor with the given type and optional filter capabilities.
private def cv_gate_field(type : String, filters : Array(String)? = nil) : JSON::Any
  raw = {"type" => JSON::Any.new(type)} of String => JSON::Any
  raw["filters"] = JSON::Any.new(filters.map { |f| JSON::Any.new(f) }) if filters
  JSON::Any.new(raw)
end

private def cv_gate_parent_doctype(name : String, fields : Hash(String, JSON::Any)) : String
  with_db do |db|
    restore_seeded_baseline(db)
    defn = Facet::Doctype::DoctypeDefinition.from_json(cv_gate_doctype_raw(name, fields).to_json)
    result = Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
    case result
    when Facet::Document::Create::Result
      result.projection.id
    else
      raise "Doctype creation failed: #{result}"
    end
  end
end

private def cv_gate_create(parent_id : String, surface : String, config : JSON::Any)
  body = JSON::Any.new({
    "name"    => JSON::Any.new("View"),
    "surface" => JSON::Any.new(surface),
    "config"  => config,
  }.transform_values &.as(JSON::Any)).to_json
  with_db do |db|
    Facet::Document::Create.call(
      db, "core", "CollectionView", body,
      Facet::RBAC::AuthContext.system,
      meta_overrides: {"parent_id" => JSON::Any.new(parent_id)},
    )
  end
end

private def cv_gate_created_id(result : Facet::Document::Create::Result | Facet::ServiceError) : String
  case result
  when Facet::Document::Create::Result
    result.projection.id
  else
    fail "expected the create to succeed: #{result}"
  end
end

private def cv_gate_update(doc_id : String, patch : String)
  with_db do |db|
    Facet::Document::Update.call(db, "core", "CollectionView", doc_id, patch, Facet::RBAC::AuthContext.system)
  end
end

# Writes a `config` straight to the stored row through the raw mutation path,
# bypassing the write doors — the way a republished doctype leaves a live view
# naming a field it just dropped.
private def cv_gate_write_raw_config(doc_id : String, config_json : String) : Nil
  with_db do |db|
    current = Facet::Mutation::Client.fetch_content(db, "core", "CollectionView", doc_id)
    next_h = current.as_h.dup
    next_h["config"] = JSON.parse(config_json)
    diff = Facet::Mutation::JsonDiff.diff(current, JSON::Any.new(next_h))
    Facet::Mutation::Client.update(
      db, "core", "CollectionView", doc_id,
      diff_json: diff.to_json,
      actioner_id: "system:test",
    )
  end
end

# An owned-child doctype (`member_of` set, `aggregate_root` false) — the
# shape a child's standalone listing runs the gate against. The parent
# doctype itself never needs to exist: the gate reads only the child's
# definition, and composition reciprocity is a Check/publish concern.
private def cv_gate_child_doctype(name : String, host : String, fields : Hash(String, JSON::Any)) : String
  with_db do |db|
    restore_seeded_baseline(db)
    fields_json = {} of String => JSON::Any
    fields.each { |k, v| fields_json[k] = v }
    raw = JSON::Any.new({
      "doctype"        => JSON::Any.new(name),
      "domain"         => JSON::Any.new("core"),
      "fields"         => JSON::Any.new(fields_json),
      "aggregate_root" => JSON::Any.new(false),
      "member_of"      => JSON::Any.new(host),
      "search"         => JSON::Any.new("{{ display_name }}"),
      "schema_version" => JSON::Any.new(1),
    }.transform_values &.as(JSON::Any))
    defn = Facet::Doctype::DoctypeDefinition.from_json(raw.to_json)
    result = Facet::Document::Create.call(db, "core", "DocType", defn.to_json, Facet::RBAC::AuthContext.system)
    case result
    when Facet::Document::Create::Result
      result.projection.id
    else
      raise "Child doctype creation failed: #{result}"
    end
  end
end

private def cv_gate_expect_422(result, field : String) : Facet::ServiceError
  case result
  when Facet::ServiceError
    result.status.should eq(422)
    details = result.details.not_nil!
    details.any? { |e| e.field == field }.should be_true
    result
  else
    fail "expected the write to be rejected (field #{field})"
  end
end

describe "CollectionView config write gate" do
  # `status` is an enum serving `equality` (the group-by case); `score` is a
  # string with `comparison` (the calendar bad-discriminator case); `due` is
  # a datetime with `comparison` (a valid calendar discriminator); `flag` is
  # a boolean with `equality` (the second group-by type).
  cv_fields = {
    "name"   => cv_gate_field("string", ["equality", "text_search"]),
    "status" => cv_gate_field("enum", ["equality"]),
    "score"  => cv_gate_field("string", ["comparison"]),
    "due"    => cv_gate_field("datetime", ["comparison"]),
    "flag"   => cv_gate_field("boolean", ["equality"]),
  }

  # The grid-rule fields: everything above plus a money field (the
  # aggregate-able case), a read-only string (the non-writable column), and
  # an object (the unsortable sort key).
  cv_grid_fields = begin
    fields = cv_fields.dup
    fields["amount"] = JSON.parse(%({"type": "money", "currency": "USD"}))
    fields["locked"] = JSON.parse(%({"type": "string", "read_only": true}))
    fields["blob"] = JSON.parse(%({"type": "object"}))
    fields
  end

  it "rejects a kanban mode outside values/custom" do
    parent_id = cv_gate_parent_doctype("CvGateKanbanMode", cv_fields)
    config = JSON.parse(%({"kanban": {"mode": "bogus"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.mode")
  end

  it "rejects kanban values mode without a group_by" do
    parent_id = cv_gate_parent_doctype("CvGateKanbanGroup", cv_fields)
    config = JSON.parse(%({"kanban": {"mode": "values"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.group_by")
  end

  it "rejects kanban values mode with a group_by that cannot serve eq" do
    parent_id = cv_gate_parent_doctype("CvGateKanbanCap", cv_fields)
    # `score` is a string: not an enum or boolean, so it never becomes a lane.
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "score"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.group_by")
  end

  it "names the field and the missing capability when a group_by field lacks eq (F10-01)" do
    fields = cv_fields.dup
    # A declared enum with no `filters` at all — the F10 `lab` fixture shape.
    fields["bare"] = cv_gate_field("enum")
    parent_id = cv_gate_parent_doctype("CvGateKanbanNoCap", fields)
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "bare"}}))
    err = cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.group_by")
    detail = err.details.not_nil!.find! { |e| e.field == "config.kanban.group_by" }
    # The key WAS provided: the message must not claim it is absent.
    detail.message.not_nil!.should_not contain("needs a group-by field")
    detail.message.not_nil!.should contain("'bare'")
    detail.message.not_nil!.should contain("equality")
  end

  it "rejects a kanban group_by that names a field absent from the parent doctype (F10-02)" do
    parent_id = cv_gate_parent_doctype("CvGateKanbanStale", cv_fields)
    # `ghost` is unknown: the create door refuses it instead of clearing it.
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "ghost"}}))
    err = cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.group_by")
    detail = err.details.not_nil!.find! { |e| e.field == "config.kanban.group_by" && e.code == "unknown_field" }
    detail.message.should contain("ghost")
  end

  it "rejects kanban custom mode without lanes" do
    parent_id = cv_gate_parent_doctype("CvGateKanbanLanes", cv_fields)
    config = JSON.parse(%({"kanban": {"mode": "custom", "lanes": []}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.lanes")
  end

  it "saves a valid kanban values view" do
    parent_id = cv_gate_parent_doctype("CvGateKanbanOk", cv_fields)
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "status"}}))
    cv_gate_created_id(cv_gate_create(parent_id, "kanban", config)).should_not be_empty
  end

  it "rejects a replicated kanban group_by — the lane move would 422" do
    fields = cv_fields.dup
    fields["client"] = JSON.parse(%({"type": "reference", "doctype": "clients.Company"}))
    fields["mirrored"] = JSON.parse(%({"type": "enum", "filters": ["equality"], "replicate": {"via": "client", "field": "state"}}))
    parent_id = cv_gate_parent_doctype("CvGateKanbanReplica", fields)
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "mirrored"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "kanban", config), "config.kanban.group_by")
  end

  it "rejects a calendar discriminator that is not a date field" do
    parent_id = cv_gate_parent_doctype("CvGateCalBad", cv_fields)
    config = JSON.parse(%({"calendar": {"discriminator": "score"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "calendar", config), "config.calendar.discriminator")
  end

  it "rejects a calendar discriminator without the window operators" do
    fields = cv_fields.dup
    # A date field with no capability serves neither `gte` nor `lte`.
    fields["started"] = cv_gate_field("date")
    parent_id = cv_gate_parent_doctype("CvGateCalCap", fields)
    config = JSON.parse(%({"calendar": {"discriminator": "started"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "calendar", config), "config.calendar.discriminator")
  end

  it "names the field and the missing capability when a discriminator lacks comparison (F10-01)" do
    fields = cv_fields.dup
    fields["started"] = cv_gate_field("date")
    parent_id = cv_gate_parent_doctype("CvGateCalNoCap", fields)
    config = JSON.parse(%({"calendar": {"discriminator": "started"}}))
    err = cv_gate_expect_422(cv_gate_create(parent_id, "calendar", config), "config.calendar.discriminator")
    detail = err.details.not_nil!.find! { |e| e.field == "config.calendar.discriminator" }
    # The key WAS provided: the message must not claim it is absent.
    detail.message.not_nil!.should_not contain("needs a discriminator field")
    detail.message.not_nil!.should contain("'started'")
    detail.message.not_nil!.should contain("comparison")
  end

  it "rejects a calendar discriminator that names a field absent from the parent doctype (F10-02)" do
    parent_id = cv_gate_parent_doctype("CvGateCalStale", cv_fields)
    config = JSON.parse(%({"calendar": {"discriminator": "ghost"}}))
    err = cv_gate_expect_422(cv_gate_create(parent_id, "calendar", config), "config.calendar.discriminator")
    detail = err.details.not_nil!.find! { |e| e.field == "config.calendar.discriminator" && e.code == "unknown_field" }
    detail.message.should contain("ghost")
  end

  it "saves a valid calendar view" do
    parent_id = cv_gate_parent_doctype("CvGateCalOk", cv_fields)
    config = JSON.parse(%({"calendar": {"discriminator": "due"}}))
    cv_gate_created_id(cv_gate_create(parent_id, "calendar", config)).should_not be_empty
  end

  it "rejects a table column key absent from the parent doctype (F10-02)" do
    parent_id = cv_gate_parent_doctype("CvGateTableBad", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "ghost"}]}))
    # A create has no prior state: an unknown key is a caller mistake, so the
    # door refuses it instead of answering `201` with the entry dropped.
    cv_gate_expect_422(cv_gate_create(parent_id, "table", config), "config.columns.1.key")
  end

  it "rejects a table create whose every column key is unknown" do
    parent_id = cv_gate_parent_doctype("CvGateTableAllStale", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "ghost"}]}))
    cv_gate_expect_422(cv_gate_create(parent_id, "table", config), "config.columns.0.key")
  end

  it "rejects a table view with no columns" do
    parent_id = cv_gate_parent_doctype("CvGateTableEmpty", cv_fields)
    config = JSON.parse(%({"columns": []}))
    cv_gate_expect_422(cv_gate_create(parent_id, "table", config), "config.columns")
  end

  it "rejects duplicate table column keys" do
    parent_id = cv_gate_parent_doctype("CvGateTableDup", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "name"}]}))
    err = cv_gate_expect_422(cv_gate_create(parent_id, "table", config), "config.columns.1.key")
    detail = err.details.not_nil!.find! { |e| e.field == "config.columns.1.key" && e.code == "duplicate_value" }
    detail.message.should contain("name")
  end

  it "accepts system timestamp columns" do
    parent_id = cv_gate_parent_doctype("CvGateTableTs", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "created_at"}]}))
    cv_gate_created_id(cv_gate_create(parent_id, "table", config)).should_not be_empty
  end

  it "accepts the parent_id column on an owned-child doctype" do
    parent_id = cv_gate_child_doctype("CvGateChildCol", "CvGateHost", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "parent_id"}]}))
    cv_gate_created_id(cv_gate_create(parent_id, "table", config)).should_not be_empty
  end

  it "drops the parent_id column on an aggregate-root doctype" do
    parent_id = cv_gate_parent_doctype("CvGateRootCol", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "parent_id"}]}))
    # A root's rows never carry `parent_id` — the create door refuses it.
    cv_gate_expect_422(cv_gate_create(parent_id, "table", config), "config.columns.1.key")
  end

  it "validates the submitted config on an update" do
    parent_id = cv_gate_parent_doctype("CvGateUpdate", cv_fields)
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "status"}}))
    doc_id = cv_gate_created_id(cv_gate_create(parent_id, "kanban", config))

    result = cv_gate_update(doc_id, %({"config": {"kanban": {"mode": "bogus"}}}))
    cv_gate_expect_422(result, "config.kanban.mode")
  end

  it "replaces the stored config on write instead of merging it" do
    parent_id = cv_gate_parent_doctype("CvGateReplace", cv_fields)
    config = JSON.parse(%({"kanban": {"mode": "values", "group_by": "status", "page_size": 50}}))
    doc_id = cv_gate_created_id(cv_gate_create(parent_id, "kanban", config))

    result = cv_gate_update(doc_id, %({"config": {"kanban": {"mode": "values", "group_by": "flag"}}}))
    case result
    when Facet::Document::Update::Result
      kanban = result.projection.content["config"]["kanban"]
      kanban["group_by"].as_s.should eq("flag")
      # The stale `page_size` from the previous version is gone, not merged.
      kanban["page_size"]?.should be_nil
    else
      fail "expected the update to succeed: #{result}"
    end
  end

  it "saves a valid grid view" do
    parent_id = cv_gate_parent_doctype("CvGateGridOk", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "amount", "summary": "sum"}, {"key": "created_at"}], "grid": {"frozen": 1, "sort": ["-amount"], "filters": {"name__match": "acme", "search": "deal"}}}))
    cv_gate_created_id(cv_gate_create(parent_id, "grid", config)).should_not be_empty
  end

  it "rejects a grid column key absent from the parent doctype (F10-02)" do
    parent_id = cv_gate_parent_doctype("CvGateGridCol", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "ghost"}]}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.columns.1.key")
  end

  it "rejects duplicate grid column keys" do
    parent_id = cv_gate_parent_doctype("CvGateGridDup", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}, {"key": "name"}]}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.columns.1.key")
  end

  it "rejects a grid view with no columns" do
    parent_id = cv_gate_parent_doctype("CvGateGridEmpty", cv_grid_fields)
    config = JSON.parse(%({"columns": []}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.columns")
  end

  it "rejects an unknown summary aggregate" do
    parent_id = cv_gate_parent_doctype("CvGateGridSum", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "amount", "summary": "median"}]}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.columns.0.summary")
  end

  it "rejects a field aggregate on a non-numeric field" do
    parent_id = cv_gate_parent_doctype("CvGateGridSumType", cv_grid_fields)
    # `name` is a string — the read-time aggregate would answer 422.
    config = JSON.parse(%({"columns": [{"key": "name", "summary": "sum"}]}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.columns.0.summary")
  end

  it "rejects editable true on a non-writable field" do
    parent_id = cv_gate_parent_doctype("CvGateGridEdit", cv_grid_fields)
    # `locked` is read_only in the schema; `created_at` never edits.
    config = JSON.parse(%({"columns": [{"key": "locked", "editable": true}, {"key": "created_at", "editable": true}]}))
    result = cv_gate_create(parent_id, "grid", config)
    err = cv_gate_expect_422(result, "config.columns.0.editable")
    err.details.not_nil!.any? { |e| e.field == "config.columns.1.editable" }.should be_true
  end

  it "accepts editable true on a writable field" do
    parent_id = cv_gate_parent_doctype("CvGateGridEditOk", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name", "editable": true}]}))
    cv_gate_created_id(cv_gate_create(parent_id, "grid", config)).should_not be_empty
  end

  it "accepts the editable false opt-out on a replicated field" do
    fields = cv_grid_fields.dup
    fields["client"] = JSON.parse(%({"type": "reference", "doctype": "clients.Company"}))
    fields["client_name"] = JSON.parse(%({"type": "string", "replicate": {"via": "client", "field": "name"}}))
    parent_id = cv_gate_parent_doctype("CvGateGridReplicaOk", fields)
    config = JSON.parse(%({"columns": [{"key": "client_name", "editable": false}]}))
    cv_gate_created_id(cv_gate_create(parent_id, "grid", config)).should_not be_empty
  end

  it "rejects editable true on a replicated field" do
    fields = cv_grid_fields.dup
    fields["client"] = JSON.parse(%({"type": "reference", "doctype": "clients.Company"}))
    fields["client_name"] = JSON.parse(%({"type": "string", "replicate": {"via": "client", "field": "name"}}))
    parent_id = cv_gate_parent_doctype("CvGateGridReplica", fields)
    # The replication system owns the value — a caller write answers 422.
    config = JSON.parse(%({"columns": [{"key": "client_name", "editable": true}]}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.columns.0.editable")
  end

  it "rejects a grid.frozen outside 0..columns.length" do
    parent_id = cv_gate_parent_doctype("CvGateGridFrozen", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"frozen": 2}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.frozen")
  end

  it "rejects a non-integer grid.frozen" do
    parent_id = cv_gate_parent_doctype("CvGateGridFrozenType", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"frozen": "1"}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.frozen")
  end

  it "rejects a grid filter that names an unknown field" do
    parent_id = cv_gate_parent_doctype("CvGateGridFilter", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"ghost__eq": "x"}}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.filters.ghost__eq")
  end

  it "rejects a grid filter whose operator the field does not serve" do
    parent_id = cv_gate_parent_doctype("CvGateGridFilterOp", cv_grid_fields)
    # `name` serves equality and text_search — not the comparison family.
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"name__gte": 1, "created_at__match": "x"}}}))
    result = cv_gate_create(parent_id, "grid", config)
    err = cv_gate_expect_422(result, "config.grid.filters.name__gte")
    err.details.not_nil!.any? { |e| e.field == "config.grid.filters.created_at__match" }.should be_true
  end

  it "rejects an array value for a single-value grid filter (F10-N2)" do
    parent_id = cv_gate_parent_doctype("CvGateGridFilterArray", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"status__eq": ["active", "draft"]}}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.filters.status__eq")
  end

  it "accepts an array value for the __in grid filter" do
    parent_id = cv_gate_parent_doctype("CvGateGridFilterIn", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"status__in": ["active", "draft"]}}}))
    cv_gate_created_id(cv_gate_create(parent_id, "grid", config)).should_not be_empty
  end

  it "rejects a suffixed search filter but accepts the bare key" do
    parent_id = cv_gate_parent_doctype("CvGateGridSearch", cv_grid_fields)
    bad = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"search__eq": "x"}}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", bad), "config.grid.filters.search__eq")

    good = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"search": "deal"}}}))
    cv_gate_created_id(cv_gate_create(parent_id, "grid", good)).should_not be_empty
  end

  it "accepts the reserved parent_id__eq grid filter on an owned child" do
    parent_id = cv_gate_child_doctype("CvGateGridParent", "CvGateHost", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"parent_id__eq": "core.CvGateHost.01ABC"}}}))
    cv_gate_created_id(cv_gate_create(parent_id, "grid", config)).should_not be_empty
  end

  it "rejects a suffixed parent_id grid filter on an owned child" do
    parent_id = cv_gate_child_doctype("CvGateGridParentOp", "CvGateHost", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"parent_id__ne": "core.CvGateHost.01ABC"}}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.filters.parent_id__ne")
  end

  it "rejects the parent_id__eq grid filter on an aggregate-root doctype" do
    parent_id = cv_gate_parent_doctype("CvGateGridParentRoot", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"parent_id__eq": "core.X.01ABC"}}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.filters.parent_id__eq")
  end

  it "rejects an unknown grid sort field (F10-02)" do
    parent_id = cv_gate_parent_doctype("CvGateGridSort", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"sort": ["-ghost", "-name"]}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.sort.0")
  end

  it "rejects a grid filter that names an unknown field" do
    parent_id = cv_gate_parent_doctype("CvGateGridFilter", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"filters": {"ghost__eq": "x"}}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.filters.ghost__eq")
  end

  it "rejects an unsortable grid sort field" do
    parent_id = cv_gate_parent_doctype("CvGateGridSortType", cv_grid_fields)
    # `blob` is an object — no sort expression exists for it.
    config = JSON.parse(%({"columns": [{"key": "name"}], "grid": {"sort": ["blob"]}}))
    cv_gate_expect_422(cv_gate_create(parent_id, "grid", config), "config.grid.sort.0")
  end

  it "validates a submitted grid config on an update" do
    parent_id = cv_gate_parent_doctype("CvGateGridUpdate", cv_grid_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}]}))
    doc_id = cv_gate_created_id(cv_gate_create(parent_id, "grid", config))

    result = cv_gate_update(doc_id, %({"surface": "grid", "config": {"columns": [{"key": "name"}], "grid": {"frozen": 9}}}))
    cv_gate_expect_422(result, "config.grid.frozen")
  end

  it "drops a stale column key on an update instead of trapping the save" do
    parent_id = cv_gate_parent_doctype("CvGateUpdatePrune", cv_fields)
    config = JSON.parse(%({"columns": [{"key": "name"}]}))
    doc_id = cv_gate_created_id(cv_gate_create(parent_id, "table", config))

    # The create door refuses an unknown key, so the stale entry reaches the
    # stored config only through the raw mutation path (a republish drops a
    # field the view still names). Simulate that: write a config carrying a
    # ghost key straight to the row, then save through the update door.
    cv_gate_write_raw_config(doc_id, %({"columns": [{"key": "name"}, {"key": "ghost"}]}))

    result = cv_gate_update(doc_id, %({"config": {"columns": [{"key": "name"}, {"key": "ghost"}]}}))
    case result
    when Facet::Document::Update::Result
      keys = result.projection.content["config"]["columns"].as_a.map(&.["key"].as_s)
      keys.should eq(["name"])
    else
      fail "expected the update to succeed: #{result}"
    end
  end

  it "reports a stale table column key as a check warning" do
    parent_id = cv_gate_parent_doctype("CvGateCheckStale", cv_fields)
    doc_id = cv_gate_created_id(cv_gate_create(parent_id, "table", JSON.parse(%({"columns": [{"key": "name"}]}))))
    cv_gate_write_raw_config(doc_id, %({"columns": [{"key": "name"}, {"key": "ghost"}]}))
    with_db do |db|
      result = Facet::Doctype::Check.call(db, parent_id).as(Facet::Doctype::Check::Result)
      warnings = result.issues.select { |i| i.category == :view && i.severity == :warning }
      warnings.any? { |w| w.field == "config.columns.1.key" && w.message.includes?("ghost") }.should be_true
    end
  end
end
