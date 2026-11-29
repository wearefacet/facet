# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Facet::Document::DocURI — canonical document reference.
#
# A `DocURI` is the standard, unique, human-readable string that references
# a single Facet document. Its shape is `urn:facet:` followed by the
# document's dotted path `{domain}.{Doctype}.{id}` — the same path a
# reference field stores in JSONB:
#
#   urn:facet:{domain}.{Doctype}.{id}
#
# Optionally followed by a q-component that pins the reference to a
# specific historical state of the document:
#
#   urn:facet:{domain}.{Doctype}.{id}?state={mutation_ulid}
#
# Examples:
#
#   urn:facet:hr.Employee.01J5X2…
#   urn:facet:core.DocType.hr.Employee    # DocType registration
#   urn:facet:core.Domain.hr              # Domain registration
#   urn:facet:hr.Employee.01J5X2…?state=01J5Y…
#
# `domain` and `Doctype` follow the same naming rules enforced at doctype
# registration (see `Doctype::DoctypeDefinition`). Everything after the
# second dot is the document's `projections.id`, verbatim — typically a ULID
# for user documents, the account's email for `iam.Account` (named-id
# create), or a seed id such as `1`. It is never reshaped.
#
# The URN is derivable from the stored `projections.id`: build the dotted
# path `{domain}.{Doctype}.{id}`. Use `DocURI.from_projection_id` to derive
# from storage, and `DocURI.to_projection_id` to convert back.

module Facet::Document
  struct DocURI
    # URN namespace identifier (RFC 8141 NID).
    NID = "facet"

    # The full `urn:facet:` prefix.
    PREFIX = "urn:#{NID}:"

    # Matches the registered doctype `domain` rule:
    # lowercase alphanumeric with dashes, may start with `_` (draft),
    # cannot start with a digit.
    DOMAIN_RE = /^_?[a-z0-9][a-z0-9\-]*$/

    # Matches the registered doctype `doctype` rule:
    # CamelCase alphanumeric, cannot start with a digit.
    DOCTYPE_RE = /^[A-Z][a-zA-Z0-9]*$/

    # Matches the opaque id portion (everything after `{domain}.{Doctype}.`).
    # Named-id documents store a derived natural key — `iam.Account` stores
    # the account's email, stripped and downcased (`Document::Create.resolve_doc_id`)
    # — so the set carries the email punctuation (`@ . _ - +`), not just
    # ULID alphanumerics. `:` and `?` stay reserved by the URI grammar.
    OPAQUE_RE = /^[A-Za-z0-9._%@+-]+$/

    getter domain : String
    getter doctype : String
    getter opaque : String
    getter state : String?

    # Builds a `DocURI`. Does not validate format — use `parse` for input
    # from untrusted sources, or call `valid?` after construction.
    def initialize(@domain : String, @doctype : String, @opaque : String, @state : String? = nil)
    end

    # Convenience for building a canonical URN without going through `parse`.
    def self.build(domain : String, doctype : String, opaque : String, state : String? = nil) : self
      new(domain, doctype, opaque, state)
    end

    # Parses a string into a `DocURI`, or returns `nil` on malformed input.
    #
    # Accepts both the canonical URN form (`urn:facet:hr.Employee.opaque`)
    # and the dotted storage form (`hr.Employee.opaque`, `hr.Employee`), so
    # callers can pass either `meta.uri` or `meta.id`.
    def self.parse(str : String) : self?
      return nil if str.empty?

      # Canonical URN form: strip the prefix, parse the dotted path.
      if str.starts_with?(PREFIX)
        return parse_path(str[PREFIX.size..-1]?)
      end

      # Dotted storage form.
      parse_path(str)
    end

    # Derives a `DocURI` from a stored `projections.id`.
    #
    # The id is the opaque segment, verbatim — the URN is
    # `urn:facet:{domain}.{Doctype}.{id}`. A seed row whose stored id is
    # itself dotted (`crm.Company.1`) yields
    # `urn:facet:crm.Company.crm.Company.1`; no prefix is stripped, so the
    # URN round-trips back to the stored id that `Resolve` looks up.
    def self.from_projection_id(domain : String, doctype : String, id : String) : self
      new(domain, doctype, id)
    end

    # Converts this URI back to the `projections.id` storage form — the
    # opaque segment, which is the stored id verbatim.
    def to_projection_id : String
      @opaque
    end

    # Returns the canonical URN string, including `?state=` when set.
    def to_s(io : IO) : Nil
      io << PREFIX << @domain << '.' << @doctype << '.' << @opaque
      if s = @state
        io << "?state=" << s
      end
    end

    # True when `domain`, `doctype`, `opaque` all match their respective
    # character-class rules, and when `state` (if present) is non-empty.
    def valid? : Bool
      s = @state
      @domain.matches?(DOMAIN_RE) &&
        @doctype.matches?(DOCTYPE_RE) &&
        @opaque.matches?(OPAQUE_RE) &&
        (s.nil? || !s.empty?)
    end

    # Parses a dotted path `{domain}.{Doctype}.{id}[?state=…]` into a
    # `DocURI`. The path splits on the first two dots only: the id is
    # everything after them, whole — a named id may itself contain dots (an
    # `iam.Account` id is the account's email, a seed id is dotted).
    private def self.parse_path(path : String?) : self?
      return nil if path.nil? || path.empty?

      path, state = split_state(path)
      return nil if path.nil?

      first = path.index('.')
      return nil unless first && first > 0
      second = path.index('.', first + 1)
      # A two-segment path (`domain.Doctype`) is a meta-doctype id
      # (`core.DocType`, `core.Domain`): the opaque is the whole path.
      unless second
        uri = new(path[0...first], path[(first + 1)..], path, state)
        return uri.valid? ? uri : nil
      end
      return nil unless second > first + 1
      id = path[(second + 1)..]
      return nil if id.empty?

      uri = new(path[0...first], path[(first + 1)...second], id, state)
      uri.valid? ? uri : nil
    end

    # Splits the `?state=…` q-component off a path. Returns `{path, state}`,
    # or `{nil, nil}` when the q-component is malformed (only `state=…` with a
    # non-empty value is supported).
    private def self.split_state(path : String) : {String?, String?}
      qpos = path.index('?')
      return {path, nil} if qpos.nil?

      q = path[(qpos + 1)..]
      return {nil, nil} unless q.starts_with?("state=")
      state = q[6..-1]?
      return {nil, nil} if state.nil? || state.empty?
      {path[0...qpos], state}
    end
  end
end
