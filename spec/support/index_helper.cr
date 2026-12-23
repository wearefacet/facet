# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Index / field-definition helpers ────────────────────────────────────────
#
# Converts the concise legacy operator-string form used by index specs into
# `FilterCapability` values, builds field definitions, and counts DDL-gate
# advisory locks.

require "../../src/doctype"
require "../../src/index"

# Creates a simple field definition for testing. `operators` uses the legacy
# operator strings (e.g. `["eq", "gte"]`).
def make_field(type_name : String, operators : Array(String)? = nil, unique : Bool = false, write_only : Bool = false, read_only : Bool = false)
  type = Facet::Doctype::FieldType.parse(type_name)
  caps = operators.try { |arr| caps_for(type.type_name, arr) }
  Facet::Doctype::FieldDefinition.new(
    type: type,
    filters: caps,
    unique: unique,
    write_only: write_only,
    read_only: read_only,
  )
end

# Translates a legacy operator-string list into `FilterCapability` values.
def caps_for(type_name : String, ops : Array(String)) : Array(Facet::Doctype::FilterCapability)?
  range_ops = !(ops & ["gt", "gte", "lt", "lte", "between"]).empty?
  has = ->(op : String) { ops.includes?(op) }
  any_of = ->(list : Array(String)) { !(ops & list).empty? }
  chars = [] of Facet::Doctype::FilterCapability
  if type_name == "period" || type_name == "dateperiod"
    chars << Facet::Doctype::FilterCapability::Equality if has.call("eq")
    chars << Facet::Doctype::FilterCapability::Interval if any_of.call(["contains", "overlaps", "within"])
  elsif type_name == "money"
    caps_for_money(chars, range_ops, has)
  elsif type_name == "array"
    chars << Facet::Doctype::FilterCapability::Membership if any_of.call(["eq", "contains", "overlaps"])
  else
    caps_for_scalar(chars, range_ops, has)
  end
  chars.empty? ? nil : chars
end

# Value part of the `money` branch of `caps_for`.
private def caps_for_money(chars : Array(Facet::Doctype::FilterCapability), range_ops : Bool, has : (String -> Bool)) : Nil
  if has.call("eq") || range_ops
    chars << (range_ops ? Facet::Doctype::FilterCapability::Comparison : Facet::Doctype::FilterCapability::Equality)
  end
  chars << Facet::Doctype::FilterCapability::Currency if has.call("currency")
end

# Value part of the default branch of `caps_for`.
private def caps_for_scalar(chars : Array(Facet::Doctype::FilterCapability), range_ops : Bool, has : (String -> Bool)) : Nil
  chars << Facet::Doctype::FilterCapability::Comparison if range_ops
  chars << Facet::Doctype::FilterCapability::Equality if !range_ops && has.call("eq")
  chars << Facet::Doctype::FilterCapability::TextSearch if has.call("match")
end

# Counts granted advisory locks that make up the DDL gate's single-bigint key.
# `session: false` counts across all backends (leak checks).
def ddl_gate_lock_count(db, session : Bool = true)
  key = Facet::Index::Manager::DDL_LOCK_KEY
  db.query_one(
    "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted " \
    "AND classid = $1::oid AND objid = $2::oid AND objsubid = 1 " \
    "AND (NOT $3 OR pid = pg_backend_pid())",
    (key >> 32) & 0xFFFFFFFF, key & 0xFFFFFFFF, session,
    as: Int64,
  )
end
