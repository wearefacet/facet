# Plan — Unified predicate compilation

Status: **approved — not started.** Decisions D1–D5 confirmed by the project owner on 2026-12-14; D3 revised to implement `in` for the scope grammar. Blocked on step 0: the in-flight context-set fix must land first.

Reviewed against `0.2.7` @ `8721272d` (2026-12-14). See the version note below.

## Version note

The review checked out `8721272d`. The target tree is two commits ahead of it:

- `7e1bcd2e` — *fix(rbac): scope JSONB array and collection-reference fields (DOC-07 gap)*. This commit landed, after the checkout: the scope-path JSONB container pre-dispatch (`container_definition` / `container_clause` / `container_emit` in `src/rbac/scope_predicate.cr`), the `ContextResolver` definition fetch for `eq`/`ne`, the user-path replacement of the broken `jsonb && jsonb` overlaps clause with per-element `?` binds (`overlap_string_binds`), the `reference_binds` public helper, and validator rules for container fields.
- `ca37419e` — packages/iam follow-up; not RBAC-related.

Three review findings were therefore version artifacts: "no container emitters in `scope_predicate.cr`", "`container_clauses` binds `&&` for overlaps (runtime failure)", and "ContextResolver compiles eq/ne without a definition". All three describe `8721272d` faithfully and are fixed in the target tree. The plan keeps the underlying demand — none of these shapes has a runtime (database-backed) spec yet; the parity suite in step 5 becomes their first runtime coverage.

Everything else in the review is true of the target tree and is folded in below.

## Goal

One predicate compiler serves every WHERE-fragment build against the `projections` table:

- the collection index path (`Document::List` user filters),
- the RBAC scope paths (named scopes at enforcement time, the query-time `scope` parameter, the single-row gate),
- context-set resolution (`ContextResolver`).

Today two top-level compilers do this work: `Document::FilterCompiler` and `RBAC::ScopePredicateSql`. They share the leaf builders (`Util::FilterClauses`, `Util::FilterSet.parse_filter_key`, `Doctype::Operator`) but duplicate the routing, the value handling, and several emitters. The split already produced real divergences (§ Behavior changes). After this plan, a context set `where` compiles exactly like a filter clause on the same doctype, and no feature from either side is lost.

## Read first

- `doc/backend/rbac.md` — Named scopes, Operator semantics in SQL, Context sets
- `doc/backend/filter-set.md` — FilterSet, FilterClauses, the typed/money/range/container/reference builders
- `doc/backend/document.md` — the list WHERE assembly
- `src/document/filter_compiler.cr`, `src/document/list.cr` (`build_where_clause`, `build_named_scope_clause`, `extract_parent_filter`)
- `src/rbac/scope_predicate.cr`, `src/rbac/context_resolver.cr`, `src/rbac/enforcer_support.cr`, `src/rbac/validator.cr`
- `src/util/filter_set.cr`, `src/util/filter_clauses.cr`, `src/doctype/operator.cr`, `src/doctype/filter_capability.cr`

## Current state

| | Collection filter path | RBAC scope / context-set path |
|---|---|---|
| Entry | `FilterCompiler.compile` | `ScopePredicateParser` → `ScopePredicateSql.build_clauses` |
| Values | `JSON::Any` | string scope grammar: `$self`, `$null`, `$organizational_unit`, `$<set>`, literal |
| Failure mode | loud 422/403 | silent, fail closed (`FALSE`, `1=0`) |
| Validation time | every request | authoring time (`RBAC::Validator`) |
| Datetime / date values | normalized to UTC RFC-3339, relative values resolved | bound raw — **divergence 1** |
| Reference `eq` | dual form (bare OR qualified) via `reference_clauses` | single form; only `$self` and container values expand forms — **divergence 2** |
| Set membership | `= ANY(ARRAY[$n, …])`, one bind per value | comma-joined `string_to_array` — **divergence 3** |
| Pattern vs `$<set>` | n/a | `EXISTS (… unnest … AS v …)` never references `v`: it ILIKEs the whole comma-joined bind, unescaped — **divergence 4, a live bug** |
| Container fields | whole-array `@>` bind for eq/contains; per-element `?` OR-combined for overlaps | a second, private emitter set: flattened `?` membership; per-form `@>` for multi-form values |
| Row tokens | `id`, `created_at`, `updated_at`, `created_by`, `last_updated_by`, `search`. `parent_id` is a reserved `List` key, stripped before the compiler runs | `$doc_id`, `$parent_id` only |
| Operator coverage | full grammar incl. `in` | no `in` — the string value grammar cannot express one; this plan adds it (D3). Text `between` and comparison ops on `$self`/`$organizational_unit` degrade to `FALSE` although authoring admits them — **divergence 5** |

Frame predicates (`domain`, `doc_type`, `deleted_at`) are not per-predicate tokens on either path; every caller adds them around the compiled fragment.

Consumers of the compiler, current tree:

- `EnforcerSupport.build_scope_sql` — the single enforcement funnel. It serves `build_permission_scope_clauses`, which serves `ReadEnforcer` (scoped list branch, metadata-gate union, parent chain), `WriteEnforcer`, and `row_authorized?` (the single-row gate; the per-emit WebSocket checks ride it).
- `ContextResolver.resolve` — context sets (where + `field_expr` for the select).
- `Document::List.build_named_scope_clause` — the query-time `scope` parameter.
- `Document::Resolve` consumes the emitted clause strings; its own `string_to_array` is an id-set bind over opaque ids that cannot contain a comma. Out of scope.

## Target design

```mermaid
graph TD
    A["Document::FilterCompiler — user filters, loud gate"] --> C["Util::PredicateCompiler core"]
    B["RBAC::ScopePredicateSql — scopes and context sets, trusted gate"] --> R["RBAC::ScopeValueResolver"] --> C
    C --> L["Util::FilterClauses — range, money, typed"]
    C --> E["scalar, container, reference, system, actor emitters — one set"]
```

### Layering

The core lives in `src/util/predicate_compiler.cr`. RBAC already requires `util`; Document also requires `util`. No new cross-require between `rbac/` and `document/` appears. The public entry points keep their signatures, so callers (`list.cr`, `enforcer_support.cr`, `context_resolver.cr`) do not change:

- `Document::FilterCompiler.compile(definition, filters, offset, …)` — unchanged signature; validates loud, then delegates.
- `RBAC::ScopePredicateSql.build_clauses(predicates, scope_context, context_results, start_idx, definition)` — unchanged signature; resolves, then delegates.

### The resolved-predicate model

The core accepts one predicate shape. A resolver stage turns both input grammars into it:

- `field` — a canonical row property: a content field name, or `id` / `parent_id`. The scope tokens normalize first: `$doc_id` → `id`, `$parent_id` → `parent_id`.
- `operator` — a `Doctype::Operator`, unchanged enum. No new member.
- `value` — one of:
  - **forms**: one logical value as a list of stored forms (outer list = logical values, inner list = forms);
  - **null**: the is-null kind — no value;
  - **unsatisfiable**: an unresolved or empty set — the core emits `FALSE` for it under every operator, `eq`, `ne`, pattern, container alike. Fail closed is one mechanism now, not four.

How each grammar resolves into the model:

- a plain literal → one form;
- a reference-field value → bare + qualified forms (the `reference_binds` rule the filter path already applies);
- `$self` → the `RBAC.principal_forms` pair;
- `$organizational_unit` → the resolved path;
- `$<context_set>` → the resolved values, each with its reference forms; empty or unresolved → `unsatisfiable`;
- an `in` array value → one logical value per entry; entries are literal strings (D3);
- `$null` → the **null** value kind. It is a value, not an operator: the predicate keeps its `eq`/`ne` operator and the emitter answers `IS NULL` / `IS NOT NULL` from the pair.

### The scope value grammar gains `in`

A `where` entry value may be a string (today's whole grammar) or, under the `in` operator, an array of literal strings. `ScopeValue` gains an array kind; `ScopePredicateParser.parse_where` and `ContextSet.where` widen to carry it (`ContextSet#dependencies` reads only string values, so its DAG walk is unchanged). The validator enforces the shape: array only under `in`, at least one entry, at most `Util::FilterSet::MAX_IN_VALUES` (100), literal strings only — a `$`-prefixed entry is refused, because a set reference inside an `in` list is what `$<set>` on the same field already expresses. Admission follows the field's derived operator set, exactly like the user grammar: enum, reference, and text-scalar fields admit it; the money, range, and container ceilings exclude it.

Operator interpretation over the model:

- `eq` on a single logical value — OR of `=` across its forms.
- `ne` on a single logical value — AND of `IS DISTINCT FROM` across its forms (absent field still matches, as today).
- `ne` against a **set** (multi-value) — `NOT (lhs = ANY(…))`, exactly today's clause. This keeps excluding rows where the field is absent; it is **not** rewritten to `IS DISTINCT FROM`, which would widen access.
- `in` — all logical values flattened with their forms into `= ANY(ARRAY[$n, …])`, one bind per form, chunked (D2).
- `match` / `starts_with` — OR of the ILIKE fragment per form, `Util::LikeEscape.escape` on every bind.
- `contains` on a container field — one `@>` per form of a value, OR within the value, AND across values. A **whole-array user value binds as one array-form value** (`@> $n::jsonb`, byte-identical to today); scalar forms per-form (the scope path's current rule). This is the modeling rule that keeps the user path byte-identical while the scope path keeps its multi-form semantics.
- `overlaps` / container `eq` — per-element `?` tests over the flattened forms (both paths already agree on this shape since `7e1bcd2e`).
- `gt`/`gte`/`lt`/`lte`/`between`/range/money/currency — the existing `Util::FilterClauses` builders, single-form values only.
- null value kind with `eq` → `IS NULL`; with `ne` → `IS NOT NULL`; on a container field → the container null form, as today.

### The nil-definition contract

The core receives a nilable definition and must preserve today's behaviour when it is `nil`:

- scalar text emitters (eq, ne, pattern, null) compile — a plain text comparison needs no field type;
- type-aware routing (range, money, typed) degrades to `FALSE`;
- container routing degrades to scalar text — without a definition the core cannot detect the array shape, and a text comparison against a serialized array matches nothing, which is the current fail-closed outcome.

This contract covers two real cases: a pattern-only context set (the `ContextResolver` lazy fetch skips the definition) and `load_scope_inputs` returning `nil` for a deleted or corrupt doctype.

### What stays per-surface

- **Error contract.** The core takes a `strict` flag. User mode (strict) raises `FilterGrammarError` / `MoneyFilterError`; the Document surface maps them to 422. Trusted mode (scopes, context sets) degrades to `FALSE` instead of raising. One compilation, two failure modes, by design.
- **OR groups.** `EnforcerSupport.build_permission_scope_clauses` keeps calling the compiler once per alias and OR-ing the results. The core AND-joins one predicate list only.
- **Search.** The corpus probe emitter moves to the core; the no-template fallback policy (`extract_search_fallback` + the three-arm probe) stays at `Document::List`. Scopes can never express `search` — the validator already refuses a `search` field.
- **DAG, memoization, `SELECT DISTINCT`.** `ContextResolver` keeps its walk, memo, and projection. Only its `where` compilation changes owner.
- **Actor and system columns** (`created_at`, `created_by`, …) stay user-filter-only. The scope validator keeps admitting content fields plus `id`/`parent_id` only.
- **`parent_id`.** The core owns the `parent_id` row property (`meta->>'parent_id'`, eq/ne only). `List` keeps its reserved-key policy (`extract_parent_filter`) and hands the effective parent id to the core as a resolved predicate.

## Steps

Each step compiles (`make check`) and passes its isolated specs before the next one starts.

### Step 0 — Coordinate with the in-flight context-set fix

The other agent is fixing context set now. `context_resolver.cr` was last touched by `7e1bcd2e` (the DOC-07 container commit), not by that fix — the fix has not landed. Files in the fix's write set: `src/rbac/context_resolver.cr`, `src/rbac/context_set.cr`, likely `spec/rbac/context_resolver_spec.cr` and `spec/rbac/context_set_spec.cr`. This plan starts only after their change lands, and builds on their shape of `ContextResolver`; it must not revert anything they fixed. No stashing — AGENTS.md forbids it while several agents work.

### Step 1 — Extract the core (pure move, zero behavior change, zero spec breakage)

- Create `src/util/predicate_compiler.cr`. Move from `FilterCompiler.compile`: the bucket router (`Buckets`, `partition_filters`, `route_known_field_filter`, `route_range_filter`, `route_object_filter`, `route_typed_comparison`), the system/actor clause builders, the datetime normalization (`normalize_datetime_query_filters` and its helpers), the search bucket and the corpus-probe emitter (`add_search_filter`).
- The scalar bucket **stays served by `Util::FilterSet` in this step**: the core calls it for scalars. Nothing in `filter_set_spec.cr` breaks yet; the forms model absorbs the scalar emitter in step 2.
- `Util::FilterSet` keeps `parse_filter_key` and `MAX_IN_VALUES` — its other callers (`Audit::List`, `Index::List`, `agent_tools`, `doctype` authoring) use only those. Escaping stays in `Util::LikeEscape`; `FilterSet` has no escaping helpers of its own.
- `FilterCompiler.compile` becomes: `validate_filters!` → core call (strict mode). Its public signature and the error mapping in `List.compile_where` do not change.
- Specs: `spec/document/filter_compiler_spec.cr` and `spec/util/filter_set_spec.cr` pass with no changes. Run `crystal spec spec/document/filter_compiler_spec.cr spec/util/filter_set_spec.cr`.

### Step 2 — Stored-form value model in the core

- Introduce the resolved-predicate struct (forms / null / unsatisfiable) and the forms-based emitters. The user path resolves its values through the same model: reference fields get dual forms (this replaces the `reference_clauses` special case), `in` flattens forms, container values follow the array-as-one-form rule. Scope `in` arrays flow through the same emitter as multi-logical-value predicates.
- Apply the container modeling rule: a whole-array user value binds as one array form (`@> $n::jsonb`, unchanged); scalar forms per-form; membership flattens to `?` tests. User-path SQL shapes stay byte-identical; a snapshot-style unit spec pins one representative fragment per operator so any drift is loud.
- The scalar emitter absorbs `FilterSet`'s clause building. Move the clause-emission examples from `spec/util/filter_set_spec.cr` into the new core spec here (rewrite, keep assertions) — this is the step where that file changes, not step 1.
- New spec `spec/util/predicate_compiler_spec.cr`: the one unified unit set (forms model, null kind, unsatisfiable, membership chunking, container forms, nil-definition contract).
- `spec/rbac/scope_predicate_spec.cr` unit examples that duplicate emitter coverage collapse here (see § Spec strategy). The parser examples stay in place — `ScopePredicateParser` does not change. Run `crystal spec spec/util/predicate_compiler_spec.cr spec/document/filter_compiler_spec.cr`.

### Step 3 — RBAC resolves, the core compiles

- New `src/rbac/scope_value_resolver.cr`: `ScopePredicate` + `ScopeContext` + context results + definition → core predicates. It absorbs `$self` / `$organizational_unit` / `$<set>` / `$null` handling, the unsatisfiable marker, stored-form expansion, and per-request resolution of relative datetime literals (D5). Array `in` values resolve to one logical value per entry (D3).
- `ScopePredicateSql.build_clauses` becomes: parse (unchanged) → resolve → core call (trusted mode). Delete its private emitters (`eq_clause`, `ne_clause`, `pattern_clause`, `comparison_clause`, `dispatch_filter_clauses`, `text_comparison_clauses`, `container_definition`, `container_clause`, `container_emit`, `container_value_forms`, `json_array_param`, `self_*`, `context_set_eq`) — the core owns them now. Keep `field_expr` and the reserved-token mapping.
- The pattern-vs-`$<set>` bug fixes here: per-value binds, each `Util::LikeEscape.escape`d, OR-combined — no `unnest`, no comma join, no implicit wildcards.
- Membership binds: chunked per-value binds, 1000 values per group, OR-combined (D2). No `text[]` bind — `DB::Any` has no array member, and widening the parameter type would ripple through `build_clauses` → `build_permission_scope_clauses` → `row_authorized?`, against the signature-stability rule.
- Datetime and date normalization applies to scope values (offsets normalized, relative values resolved per request) — divergence 1 closes for `datetime` **and** `date` fields.
- `ne` against a set keeps `NOT (lhs = ANY(…))` — no widening.
- Specs: rewrite `spec/rbac/scope_predicate_sql_semantics_spec.cr` where the SQL text changed — the comma-join pins, the empty-set `1=0` → `FALSE`, and the pattern-vs-set example (the current pin preserves the bug; the scenario stays, the expectation becomes the fixed per-value, escaped clause). Every scenario example stays. `doc_id_scope_spec.cr` and `parent_id_scope_spec.cr` pass unchanged. Run `crystal spec spec/rbac/scope_predicate_sql_semantics_spec.cr spec/rbac/read_enforcer_spec.cr spec/rbac/write_enforcer_spec.cr`.

### Step 4 — Authoring parity, one owner for the operator tables

- Add `Util::PredicateCompiler.serves?(definition, field, operator, value_kind)`. `RBAC::Validator` uses it, so authoring admits exactly what the core compiles (divergence 5):
  - unservable text `between` is refused where the core cannot serve it;
  - comparison operators on `$self` and `$organizational_unit` values are refused (the runtime has always answered `FALSE` for them);
  - `contains`/`overlaps` stay refused on collection-reference fields (the compiler's collection-ref container path is reachable only through `eq`; the validator's `container_field?` check is array-only — keep the two aligned on this rule and name it).
- Admit `in` for scope predicates (D3): the array value-shape rules from § The scope value grammar gains `in` land here, alongside the compiler that serves them.
- Move `allowed_operators`, `type_supported_operators`, and `value_shape_requirement` into the core so validator and user surface share one owner. `FilterCompiler` keeps delegating methods — the `agent_tools/read.cr` and `CollectionViewGate` call sites do not change.
- Capability rule for no-filter fields (D4): the validator keeps admitting `eq` on a field with no declared `filters`, as today. Aligning with the user-path capability rule would make re-publishing deployed domains fail authoring validation; deployed instances exist. The cost — scope predicates may run on unindexed fields — is documented in `rbac.md`.
- Relative datetime values in scope predicates are admitted on `datetime` and `date` fields; clock units on a `date` field are refused at authoring, mirroring the user grammar (D5).
- Specs: `spec/rbac/validator_spec.cr` gains refusal examples (additive).

### Step 5 — Parity suite (the "all features at once" proof)

New `spec/rbac/predicate_parity_spec.cr`, database-backed — it seeds rows and runs both surfaces. Three sections:

**User-twin cases** — the same predicate runs as a user filter and as a scope `where`; the row sets must be identical:

- eq/ne on string; eq/ne on reference with bare and qualified values;
- eq on integer (numeric comparison, post-unification) and on money (numeric on the value member, post-unification);
- gt/gte/lt/lte/between on integer and datetime, with an offset-bearing value;
- `in` on a text field, an enum field, and a reference field with mixed bare/qualified entries (D3 — now a genuine cross-surface case); match/starts_with with `%` and `_` in the value;
- contains/overlaps/eq on `array`; currency on money.

**Scope-only pinned outcomes** — no user twin exists; each case asserts an explicit expected row set:

- `$null` eq → rows with the field absent or JSON null; `$null` ne → present and non-null;
- `$self` against a reference field (qualified form) and a plain string field (bare form);
- `$organizational_unit`; an empty and an unresolved set under eq/ne/pattern/container → zero rows;
- `$doc_id`; `$parent_id`;
- pattern against a two-value set → per-value matching, `%`/`_` literal (the fixed behaviour).

**Gate-level refusals** — both surfaces refuse, each at its own gate:

- `ne` on money (absent from `MONEY_OPERATOR_SET`, so both ceilings refuse);
- contains/overlaps on a collection reference (validator refusal, per step 4).

The suite also gives the container shapes (`@>` binds, `?` element tests) their first runtime coverage — until now only SQL-text specs pin them (`filter_compiler_spec.cr:334` and the `7e1bcd2e` additions).

Pin the fixture semantics: the `editor_draft_domains` set (`draft: 'true'` text comparison on a boolean) keeps its exact rows — boolean `eq` stays on the text path.

### Step 6 — Context resolver cases

`ContextResolver` keeps its interface; in the target tree it already fetches the definition whenever an eq/ne predicate exists (since `7e1bcd2e`), so dual-form and normalization apply there. Add spec cases:

- a set whose selected values contain a comma (the old comma-join would corrupt them);
- a set with more than 1000 values (chunked OR groups);
- an offset-bearing datetime and a relative datetime in a set's `where` (resolved per request);
- a dependency chain where the dependency resolves empty (fail closed end to end);
- a pattern predicate against a multi-value set, end to end.

Rewrite any `context_resolver_spec.cr` example that pinned the old SQL text; keep every scenario.

### Step 7 — Docs, index, full gates

- Update `doc/backend/rbac.md` (the compilation section now names `Util::PredicateCompiler`; the operator matrix moves there; the D4 index caveat), `doc/backend/filter-set.md` (FilterSet reduced to parse helpers and `MAX_IN_VALUES`; the core owns clause emission; drop the stale `escape_literal` mention), and `doc/backend/document.md` if its WHERE-assembly prose names moved code.
- Add the plan row to `doc/plans/README.md`. When the plan retires, its content folds into those concern docs.
- Gates, in order: `bin/ameba`, `make check`, then `make test_db_up` and one full `make test` (about 5 minutes; log to `tmp/`, never pipe). EXPLAIN-check the changed shapes once against the test database: `gin_jsonb` for the `?`/`@>` probes, `btree_numeric` / `btree_money` for typed/money, and the per-value `ANY(ARRAY[...])` membership.

## Spec strategy

Rules from the project owner:

1. Behavioral and integration examples are never deleted. When pinned SQL text changes, rewrite the assertion, keep the scenario.
2. Only duplicate unit examples may be removed, and only because the merge collapses two unit sets into one. Every removed unit example must have a surviving twin that asserts the same behaviour.

| Spec file | Action |
|---|---|
| `spec/rbac/scope_predicate_spec.cr` | Parser examples stay in place (`ScopePredicateParser` unchanged). Emitter unit examples that duplicate the core set move into `predicate_compiler_spec.cr` in step 2; only exact duplicates are deleted. |
| `spec/rbac/scope_predicate_sql_semantics_spec.cr` | Keep. Rewrites: comma-join binds → per-value binds; empty-set eq `1=0` → `FALSE`; the pattern-vs-set example (L150) re-pinned to the fixed, escaped per-value clause — the current pin preserves the bug. All scenarios stay. |
| `spec/rbac/context_resolver_spec.cr` | Keep. Rewrite pinned SQL; add the step-6 cases. |
| `spec/rbac/context_set_spec.cr` | Keep unchanged. |
| `spec/rbac/doc_id_scope_spec.cr` | Keep unchanged. Its `["1=0"]` pin (L163) comes from the read-denial / metadata-gate branch — the example's role holds only an `update` permission, so the gate denies before any scope compiles. D1 changes only the compiler-internal empty-set emission, which that example never reaches. |
| `spec/rbac/parent_id_scope_spec.cr` | Keep unchanged. |
| `spec/rbac/metadata_gate_union_spec.cr` | Keep. Rewrite the two pinned `string_to_array` scope fragments (L85, L107) to the new bind shape; scenarios stay. |
| `spec/rbac/validator_spec.cr` | Keep. Add authoring-refusal examples and the `in` array-shape acceptance/refusal examples (step 4). |
| `spec/rbac/read_enforcer_spec.cr`, `write_enforcer_spec.cr` | Keep unchanged — the behavioral net. |
| `spec/util/filter_set_spec.cr` | Keep parse examples. Clause-emission examples move to `predicate_compiler_spec.cr` in step 2 (rewritten, assertions kept). Step 1 leaves this file untouched. |
| `spec/document/filter_compiler_spec.cr` | Keep. It runs against the delegating public surface; only shapes that must not change are re-pinned. |
| `spec/document/list_spec.cr`, `list_filter_types_spec.cr` | Keep unchanged — the strongest end-to-end net. |
| `spec/util/predicate_compiler_spec.cr` | New. The one unified unit set. |
| `spec/rbac/predicate_parity_spec.cr` | New. The cross-surface proof, database-backed. |

## Behavior changes

| # | Change | Who sees it | Spec evidence |
|---|---|---|---|
| 1 | Scope and context-set `datetime` **and `date`** comparisons normalize offsets and resolve relative values per request | Scoped callers with offset-bearing or relative scope values — **widens/corrects matches**; a relative value becomes a rolling window | parity suite, datetime/date cases; resolver spec |
| 2 | Scope literal `eq` on a reference field matches bare and qualified forms | Scoped callers passing either form — **widens** | parity suite, reference cases |
| 3 | Context-set membership binds one parameter per value, chunked; no comma join | Any set whose values contain a comma — **fixes silent corruption** | step-6 spec |
| 4 | Pattern operators against `$<set>` match per value, escaped — today they ILIKE the whole comma-joined bind and never use the unnested alias | Scoped callers with multi-value sets (matched ~nothing) and single-value sets with `%`/`_` (matched as wildcards) — **widens** | semantics spec rewrite; parity suite |
| 5 | Typed routing for `eq`: integer/duration `eq` (capability declared) moves text → numeric; money `eq` moves text → numeric on the value member | Scoped callers comparing `'5'` vs `'5.0'` forms, or money amounts — **changes results** | parity suite |
| 6 | Empty-set `eq` emits `FALSE` (was `1=0`) | None — logically identical. The read-denial and metadata-gate `1=0` branches are outside the compiler and stay | semantics spec rewrite |
| 7 | Authoring refuses what the compiler cannot serve: unservable text `between`, comparison ops on `$self`/`$organizational_unit` | Domain authors — **fail loud at authoring instead of silent no-match at runtime** | validator spec |
| 8 | Trusted mode degrades malformed money literals to `FALSE` instead of raising | None expected (authoring validates) | core unit spec |
| 9 | The scope grammar gains `in`: a `where` value may be an array of literal strings under the `in` operator, served by the shared chunked membership emitter | Domain authors gain set-membership scopes; no existing predicate's result changes | parity suite `in` cases; validator examples |

Changes 1, 2, 4, and 5 widen or alter what scoped callers see. Change 9 adds authoring expressiveness without changing any existing predicate's result. Review changes 1, 2, 4, and 5 with the RBAC owners before ship; deployed instances exist. No migration is needed — scope and context-set configuration is data, and the `_migrations` ledger is untouched.

## Non-goals

- No change to the public URL filter grammar; no enum change (`Doctype::Operator` stays as it is — null is a value kind in the resolved model, not an operator).
- Array values in scope `where` maps are admitted for `in` only, with literal string entries — no `$`-tokens, no nested arrays (D3).
- No `text[]` parameter binding — `DB::Any` has no array member, and widening parameter types contradicts signature stability (D2).
- No change to `Document::Resolve`'s `string_to_array` id-set bind (opaque ids cannot contain a comma; documented there).
- No republish requirement for deployed domains (D4).
- No DB migration, no config schema change, no frontend change.
- `ContextResolver` keeps its trusted-bypass design, DAG, memoization, and `SELECT DISTINCT` projection.

## Open decisions

Approved by the project owner on 2026-12-14. D3 was revised from its draft position on review.

- **D1 — approved. Empty-set `eq` unifies on `FALSE`** (was `1=0` on the eq path). Logically identical; one mechanism. Blast radius: the compiler's internal emission only — the enforcer denial branches keep their `1=0`.
- **D2 — approved. Membership binds: chunked per-value binds**, 1000 values per group, OR-combined. The single `text[]` bind is rejected: `DB::Any` has no array member, and passing one means widening the parameter type through `build_clauses`, `build_permission_scope_clauses`, and `row_authorized?`.
- **D3 — revised by the owner: `in` joins the scope grammar.** A `where` value may be a string (as today) or, under `in`, an array of literal strings. Entries refuse `$`-tokens; the validator enforces the shape, the `MAX_IN_VALUES` bound, and the field's derived-operator ceiling; the shared chunked membership emitter serves both surfaces.
- **D4 — approved. No-filter fields stay eq-admittable for scope authoring** (today's rule). Preserves re-publishability of deployed domains; the unindexed-field cost is documented.
- **D5 — approved. Relative datetime values resolve per request** in scope and context-set predicates (a rolling window), admitted on `datetime` and `date` fields; clock units on a `date` field are refused at authoring, mirroring the user grammar.
