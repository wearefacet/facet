# Filter grammar — keys, values, and clause emission

The filter grammar turns user-facing filter expressions (and RBAC scope predicates) into PostgreSQL WHERE fragments over the `projections` table. One core owns the clause emission; this doc describes the key vocabulary (`Util::FilterSet`), the compiler that emits the clauses (`Util::PredicateCompiler`), and the type-aware builders the compiler delegates to (`Util::FilterClauses`).

## Source Files

- `src/util/filter_set.cr` — the filter-key grammar: the `field__op` split and the `__in` entry bound
- `src/util/predicate_compiler.cr` — the unified predicate compiler (`Util::PredicateCompiler`): the resolved-value model, the clause emitters, the bucket router, the system/actor clause builders, the datetime UTC normalization, and the authoring admission tables (`allowed_operators`, `serves?`)
- `src/util/filter_clauses.cr` — the type-aware clause builders (`Util::FilterClauses`): range, typed, money, container, and reference builders, shared with the RBAC scope surface
- `src/util/like_escape.cr` — the shared LIKE/ILIKE pattern escaper (`Util::LikeEscape`)

## The filter key (`Util::FilterSet`)

Every filter target is a field name optionally followed by `__<operator>` (e.g. `"salary__gte"`). A bare key means `eq`.

| Method / Constant | Returns | Description |
|---|---|---|
| `.parse_filter_key(key)` | `{String, String}` | Splits `"field__op"` into `{"field", "op"}` (defaults to `"eq"`) |
| `MAX_IN_VALUES` | `Int32` | `100` — the maximum number of entries one `__in` value may carry |
| `MAX_FILTERS` | `Int32` | `100` — the maximum number of filter keys one filter map may carry |
| `MAX_CONTAINER_VALUES` | `Int32` | `100` — the maximum number of values one container filter may carry |
| `MAX_CONTAINER_FORMS` | `Int32` | `200` — the maximum number of stored forms one container filter may emit (`MAX_CONTAINER_VALUES * 2`) |
| `MAX_FILTER_BINDS` | `Int32` | `1000` — the maximum number of binds one user filter compilation may emit |
| `MAX_TRUSTED_BINDS` | `Int32` | `10000` — the maximum number of binds one trusted scope compilation may emit |

That is the whole module. Clause emission used to live here; it moved to `Util::PredicateCompiler`, so every surface (the document filter grammar, the RBAC scope paths, context-set resolution) compiles through one emitter set.

## The unified compiler (`Util::PredicateCompiler`)

Two public entries:

- `compile_user_filters(definition, filters, offset, parent_id)` — the user filter hash, compiled in strict mode: a malformed money filter raises `Util::FilterClauses::MoneyFilterError` (the service layer surfaces a 422), a filter map above `MAX_FILTERS` or a compiled bind count above `MAX_FILTER_BINDS` raises `Util::FilterClauses::FilterGrammarError` (the service layer surfaces a 422), everything else degrades to an always-false (`FALSE`) clause. `Document::FilterCompiler` validates loud first (unknown field, unserved operator, invisible field, wrong value shape → 422/403), then delegates here.
- `compile_predicates(predicates, definition, offset, strict: false)` — the resolved-predicate model that the RBAC scope surfaces feed in trusted mode: a malformed value degrades to `FALSE` instead of raising, and a compiled bind count above `MAX_TRUSTED_BINDS` returns `FALSE` with no bind.

The resolved-value model: one predicate carries a canonical field, an operator, and a value of one of four kinds — **forms** (one or more logical values, each a list of stored binds; a reference id matches bare and qualified, `$self` matches both principal forms, a context set is one logical value per resolved entry), **null** (`eq` reads `IS NULL`, `ne` reads `IS NOT NULL`), **unsatisfiable** (`FALSE` under every operator), or **raw** (an unexpanded value for the delegated type-aware builders). A forms predicate can carry the **numeric marker**: the resolver sets it for a data value (a literal, an `in` array, or a set) on an `integer` / `duration` field, and the emitter binds it against `jsonb_as_numeric` with `::numeric` casts — the same shapes the typed bucket compiles on the user surface. Identity values are never marked.

Clause families, in compile order (the order fixes placeholder numbering; the clauses AND-compose):

1. range (`period` / `dateperiod` GiST LHS)
2. system columns (`id`, `created_at`, `updated_at`, `deleted_at`)
3. actor columns (`created_by`, `last_updated_by`)
4. typed comparisons (`integer` / `duration` / `boolean` via `jsonb_as_numeric` / `jsonb_as_boolean`)
5. money (`facet_money_value_as_numeric` + `__currency`)
6. container (`array` / collection-reference JSONB containment)
7. reference (dual-form bare/qualified matches)
8. plain scalars (text extraction)
9. `search` (trigram ILIKE over the accent-folded corpus; bare key only)
10. `parent_id` (the reserved `meta->>'parent_id'` linkage)

Membership binds are chunked: one `= ANY(ARRAY[...])` group carries at most 1000 binds (`MEMBERSHIP_CHUNK`); a longer value list splits into OR-combined groups, so a large context set stays inside the driver's parameter ceiling.

### Text and pattern operators (`__eq`, `__ne`, `__match`, `__starts_with`, `__in`)

| Suffix | SQL Output | Example |
|---|---|---|
| *(none)* / `__eq` | `content->>'field' = $n` | `name=Alice` |
| `__ne` | `content->>'field' IS DISTINCT FROM $n` | `status__ne=archived` |
| `__in` | `content->>'field' = ANY(ARRAY[$n, $n+1, …])` | `status__in=[open,won]` |
| `__match` | `content->>'field' ILIKE '%' \|\| $n \|\| '%' ESCAPE '\'` | `name__match=smith` |
| `__starts_with` | `content->>'field' ILIKE $n \|\| '%' ESCAPE '\'` | `name__starts_with=Al` |

On `integer` / `duration` fields `__eq` / `__ne` route through the typed builder when the field declares `equality` / `comparison` (see below), so the `btree_numeric` index stays usable. Without that declaration they stay on the text path, so a unique integer field keeps its text `unique_btree`.

`Util::FilterSet::MAX_IN_VALUES` (100) bounds the array: a longer array degrades to `FALSE` at compile time (the REST backstop), while the agent surfaces raise `InvalidParams` naming the bound before any SQL runs. An empty array degrades to `FALSE` — no value in an empty set matches. On `enum` fields the entries are the stored enum keys, matched as exact text.

### Pattern escaping

`__match` is a **contains-substring** match (`%term%`) and `__starts_with` is a **prefix** match (`term%`); both are case-insensitive. The bound value passes through `Util::LikeEscape.escape`, which escapes the PostgreSQL LIKE/ILIKE special characters (`\`, `%`, `_`), and the SQL fragment carries an explicit `ESCAPE '\'` clause. A `%` or `_` in the caller's value is therefore matched **literally**, never as a wildcard — a filter for `50%off` binds the escaped form `50\%off`. The same escape contract applies to every ILIKE surface in the codebase: the search filter (which folds the term through `Util::DiacriticFold` **before** escaping, since folding never creates a metacharacter), the `id__match` system-column branch, and the scope pattern emitters (one escaped bind per resolved context-set value).

### Typed comparison operators (`__eq`, `__ne`, `__gt`, `__gte`, `__lt`, `__lte`, `__between`, `__in`)

For `integer` / `duration` fields, `__gt`, `__gte`, `__lt`, `__lte`, `__between`, and `__in` are typed; `__eq` / `__ne` join them when the field declares an `equality` / `comparison` capability (the `btree_numeric` index exists). For `boolean` fields, the ordering operators are typed; `__eq` / `__ne` stay on the text path because the boolean index is a plain btree on `content->>'field'`. `Util::FilterClauses.typed_clauses` intercepts the typed operators and reads the JSONB value directly via IMMUTABLE cast helpers selected from the doctype field's declared type:

| Field type | LHS expression |
|---|---|
| `integer`, `duration` | `jsonb_as_numeric(content->'field')` |
| `boolean` | `jsonb_as_boolean(content->'field')` |

The bound value is coerced to the matching SQL type on the parameter side (`$n::numeric` / `$n::boolean`), so a query-string string value (`age__gt=20`, parsed as `JSON::Any(String)`) and a JSON-body numeric value (`age__gt: 20`, parsed as `JSON::Any(Int64)`) compile to the same numeric comparison. On the list path a non-array `__between` value raises before the builder runs (`Document::FilterCompiler` shape validation, reason `malformed_filter_value`); inside the builder — and for direct `Util::FilterClauses` callers — a non-array or wrong-arity `__between` still degrades to `FALSE` rather than raising.

For text-typed fields (`string`, `date`, `datetime`, `enum`, …) these operators remain text comparisons — text comparison is correct for them (datetime is stored as tz-normalized RFC-3339, which is lexicographically sortable).

The per-type operator ceilings (`Doctype.supported_operators` in `src/doctype/filter_capability.cr`) are the single source both the clause routing and the derived `operators` metadata intersect with: `FieldDefinition#operators` and `Doctype::DerivedOperators` never stamp an operator outside the field type's ceiling, so the frontend filter bar cannot offer an operator this compiler would answer `unsupported_filter_operator` (`comparison` fans out to `ne` on a money field, but the money builder does not serve it — the metadata drops it).

### Money operators (`__eq`, `__gt`, `__gte`, `__lt`, `__lte`, `__between`, `__currency`)

`money` fields route through `Util::FilterClauses.money_clauses` and the IMMUTABLE `facet_money_value_as_numeric(content->'field')` helper for value comparisons, plus `content#>>'{field,currency}'` for the `__currency` operator. The RBAC scope path shares the builder — a scope `eq` literal on a money field compiles to the same numeric value-member clause as the user filter.

| Operator | Value form | SQL output |
|---|---|---|
| `__eq` / `__gt` / `__gte` / `__lt` / `__lte` | `"<amount>"` or `"<CCY> <amount>"` | `facet_money_value_as_numeric(content->'field') OP $n::numeric` (+ optional `AND content#>>'{field,currency}' = $n+1` when `CCY` prefix is present) |
| `__between` | `["<CCY> <a>", "<CCY> <b>"]` (shared CCY) | `facet_money_value_as_numeric(content->'field') BETWEEN $n::numeric AND $n+1::numeric` (+ optional currency predicate) |
| `__currency` | `"<CCY>"` | `content#>>'{field,currency}' = $n` |

The filter value grammar accepts a currency-prefixed `"<CCY> <amount>"` form (parsed by `Util::MoneyFilterValue`) that adds a same-row currency predicate, or a bare `"<amount>"` form that compares numerically across all currencies. Unknown currency tickers or malformed amounts raise `Util::FilterClauses::MoneyFilterError` which `List.call` surfaces as a 422 (trusted mode degrades to `FALSE`). Mixed-currency `__between` bounds are also rejected with 422 (cross-currency ranges are ambiguous as a filter). See [`util-money.md`](util-money.md) for the money data shape and [`index-management.md`](index-management.md#money-indexes-money) for the supporting composite indexes.

### Range operators (`__contains`, `__overlaps`, `__within`)

These operators apply **only** to `period` and `dateperiod` fields. Their clauses are built by `Util::FilterClauses.range_clauses`, which takes the doctype definition, identifies range-type fields, and expands the LHS into the matching `facet_tstzrange(content#>>'{field,start}', content#>>'{field,end}')` / `facet_daterange(...)` expression so the GiST range index is used.

| Suffix | SQL Output | Index |
|---|---|---|
| `__contains` (single point) | `facet_tstzrange(content#>>'{f,start}', content#>>'{f,end}') @> $n::timestamptz` | GiST range (`gist_tstzrange` / `gist_daterange`) |
| `__contains` (interval) | `... @> tstzrange($n, $n+1, '[)')` | GiST range |
| `__overlaps` | `... && tstzrange($n, $n+1, '[)')` | GiST range |
| `__within` | `... <@ tstzrange($n, $n+1, '[)')` | GiST range |
| `__eq` (on a range field) | `... = tstzrange($n, $n+1, '[)')` | GiST range |

The LHS uses the IMMUTABLE wrapper functions (`facet_tstzrange` / `facet_daterange`) so the WHERE expression matches the GiST index expression byte-for-byte — PostgreSQL's planner matches on the parsed expression tree, so using the raw `tstzrange(...)` constructor in the WHERE clause would NOT use the index.

### JSONB container fields (`array`, collection references)

An `array` field, or a `reference` field with `collection: true`, stores a JSONB array — `content->>'field'` serializes the whole array into one text blob, so the container emitters bind element tests and `@>` arrays from the value's stored forms instead: `Eq`/`Overlaps` → per-element `content->'field' ? $n` tests OR-combined; `Contains` → `content->'field' @> $n::jsonb` (a whole-array user value binds as one array form, byte-identical to the pre-unification shape); `$null` with `eq` → `content->'field' IS NULL`; every other operator → `FALSE`. See [`rbac.md`](rbac.md) for the scope-side container rules (collection references serve `eq` only).

### Resource caps

The compiler bounds the work a filter map can ask for. On the user path, `Document::FilterCompiler` raises `FilterGrammarError` and `Document::List` answers `422`. On the trusted scope path, the emitter degrades to `FALSE`.

| Cap | Constant | User path | Trusted path |
| --- | --- | --- | --- |
| Filter keys | `MAX_FILTERS` (100) | `too_many_filters` (`422`) from `Document::FilterCompiler` and `compile_user_filters` | — |
| One container value list | `MAX_CONTAINER_VALUES` (100) | `too_many_filter_values` (`422`) from `Document::FilterCompiler`; direct `compile_user_filters` degrades to `FALSE` | Over-cap container predicate degrades to `FALSE` |
| One container form list | `MAX_CONTAINER_FORMS` (200) | Over-cap emitter output degrades to `FALSE` | Over-cap emitter output degrades to `FALSE` |
| Compiled binds | `MAX_FILTER_BINDS` (1000) | `too_many_filter_binds` (`422`) | `MAX_TRUSTED_BINDS` (10000) → `FALSE` |

`compile_predicates` returns `{"FALSE"}` with no binds when the accumulated bind count passes `MAX_TRUSTED_BINDS`. Membership and pattern emitters also fail closed when one clause would emit more than `MAX_TRUSTED_BINDS` forms.

### Authoring admission (one owner for the operator tables)

`Util::PredicateCompiler.allowed_operators(definition, field)` returns the operator suffixes the grammar serves for a field — the derived set from the field's declared `filters` capabilities (plus the `in`/`ne` ride-alongs on `eq`) intersected with the type's runtime ceiling. `Document::FilterCompiler` and `RBAC::Validator` both ask it, so the user surface and scope authoring refuse the same operator set. `serves?(definition, field, operator, shape)` is the value-side admission matrix the scope validator asks per value shape (literal, `$self`/`$organizational_unit`, context set, `$null`, `in` array) — authoring admits exactly what the runtime compiles.

## Usage in Document::List

`Document::List` calls `Document::FilterCompiler.compile(definition, filters, offset)` as its only filter-compile step. That validates the raw hash loud (unknown field → 422, unserved operator → 422, invisible field → 403, wrong value shape → 422, too many filters → 422, over-cap container values → 422) and delegates to `Util::PredicateCompiler.compile_user_filters`, which runs the partition, the datetime UTC normalization, and every clause family above and rejects a bind count above `MAX_FILTER_BINDS` with `too_many_filter_binds` (422). The reserved `parent_id` filter (extracted by `List`) compiles as the `meta->>'parent_id'` equality. See [`document.md`](document.md) for the list pipeline and [`rbac.md`](rbac.md) for the scope surface.
