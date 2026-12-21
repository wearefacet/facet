# Templating

Jinja2 template rendering for derived document surfaces. One concern serves both the `display_name` label and the `search` corpus: each is a doctype-level Jinja2 template rendered in Crystal at mutation time.

## Source files

- `src/templating.cr` — module root and the `Templating::Error` / `Templating::ReferenceResolver` definitions
- `src/templating/engine.cr` — `Templating::Engine`: compile cache, render, AST root collection
- `src/templating/context.cr` — `Templating::Context`: variable bindings for a document mutation

## Public API

| Entry point | Purpose |
|---|---|
| `Templating::Engine.compile(source)` | Compiles (and caches) a template. Raises `Templating::Error` on invalid syntax. |
| `Templating::Engine.configure(max_entries, max_source_bytes)` | Replaces the compile-cache bounds and clears cached templates. Both values must be positive. |
| `Templating::Engine.render(source, bindings)` | Renders a template. Raises `Templating::Error` on a runtime failure. |
| `Templating::Engine.roots(source)` | Collects the root variable names of a template, including tag argument expressions — used by `Doctype::Validation` for authoring-time checks. Raises `Templating::Error` when a tag cannot be inspected. |
| `Templating::Engine.paths(source)` | Collects the literal variable paths (`a.b`, `content['salary']`) of a template, including tag argument expressions — used by `Doctype::Validation` and `Doctype::Check` to resolve fields referenced by shared templates. Raises `Templating::Error` when a tag cannot be inspected. |
| `Templating::Context.build(definition, content, resolver?, display_name?)` | Builds the `Crinja::Variables` bindings for a document mutation. |
| `Templating::ReferenceResolver` | Abstract protocol for reference resolution (see `Document::DisplayName::DatabaseReferenceResolver`). |

Consumers:

- `Document::DisplayName.compute` — renders `definition.display_name` into the projection label (truncated to 255 chars).
- `Document::Search.compute` — renders `definition.search` into the trigram-search corpus (whitespace-normalised, truncated to 256 chars). A doctype with no template renders nothing; its corpus is the folded display_name (see [`search.md`](search.md) → Which doctypes join search).
- `Doctype::Validation.validate_display_name` / `validate_search` — compile the template, check every root variable against the doctype fields and the reserved variables (`content`; `display_name` in `search` templates only), and reject secret fields and fields carrying sensitivity `tags` (including nested paths, the reserved `content` variable, tag conditions, and assignments). The `search` corpus and `display_name` label are shared across roles, so tagged values must not enter either template. A shared template that uses a tag whose dependencies cannot be checked is rejected (fail closed).
- `Doctype::Validation.shared_column_leaks` — runtime guard for definitions stored before the shared-template gate. `Document::List` redacts `display_name` and restricts the `search` filter to the row id; `Search::Query` omits the doctype or redacts labels. See [`doctype-system.md`](doctype-system.md) → `Doctype::Validation`.
- Portable import `display_name` backfill — runs after the import commits. It rescues `Templating::Error` from root inspection or render, logs a warning, and skips the refresh, so a legacy template cannot fail a committed import.

## Binding rules

Context variables come from the doctype definition and the post-mutation content:

- Every declared field name is bound as a top-level variable: `{{ first_name }}`, `{{ address.postal_code }}`.
- The raw content tree is exposed as `{{ content.address.postal_code }}` for advanced templates.
- The reserved `display_name` variable carries the document's display label when the caller supplies one (`Document::Search` passes it for `search` templates). Without a value it renders empty, like an absent optional field. It binds after the field loop, so it wins over a field of the same name — the same precedence `content` has. A `display_name` template cannot reference it: the validator rejects the self-reference.
- The document `id` is not bindable. `validate_template` requires every
  template root variable to be a declared field or a reserved variable
  (`content`, plus `display_name` in `search` templates), and `id` is
  neither — a template root of `{{ id }}` is rejected at authoring time
  (`'id' is not defined in the doctype fields`, e.g. in `display_name`).
  There is no `id` binding at runtime either: `Templating::Context.build`
  binds the declared fields and the reserved variables only
  (`src/templating/context.cr`). A doctype whose documents carry a
  human-facing identifier declares a dedicated unique string field for it
  and templates that field.
- Reference fields resolve to the referenced document's stored `display_name` via the injected resolver; unresolved references fall back to the target doctype's bare name (never the raw id). Collection references resolve to the first element.
- Money fields (declared `money`, or money-shaped objects nested in content) render as `"<currency> <value>"` (e.g. `USD 120000`).
- Missing fields render empty and never fail the render — an absent optional field is a normal data state.
- Autoescape is off; templates produce plain text. Compiled templates are cached per source string within the bounds below.

## Compile-cache bounds

The engine retains successful compilations by source string. The default bounds are 512 entries and 1,048,576 source bytes. `cache.template_compile_capacity` and `cache.template_compile_source_bytes` set these bounds at boot. Both values must be positive. Exceeding either bound evicts the least recently used entry. A cache read updates the LRU order.

A source over the byte bound still compiles and renders, but the engine does not retain it. Failed compiles never enter the cache. The next read after an eviction compiles the source again. Compilation, cache access, environment construction, and rendering keep their existing mutex protection.

## Quirks

- **Missing fields are safe; real errors are fatal.** A nested path over an absent optional field renders empty. But an invalid filter, a type error, or bad syntax raises `Templating::Error` — the mutation is rejected and its transaction rolls back. A post-commit caller that must not fail the committed operation (the portable import `display_name` backfill) rescues `Templating::Error` and skips the refresh instead.
- **Empty strings are truthy.** Crinja deviates from Jinja2's Python truthiness: `{{ nick }}` set to `""` passes `{% if nick %}`. Compare explicitly (`{{ nick == '' }}`) when the empty value must follow the false branch.
- **Tag arguments are inspected, and unsupported tags fail closed.** `Templating::Engine.roots` and `Templating::Engine.paths` parse the raw tag argument tokens for `if`, `elif`, `for`, `set`, `with`, `filter`, `do`, and `autoescape`, plus the argument-free `else` and `raw` tags. A condition (`{% if salary > 100000 %}`) or an assignment (`{% set hidden = salary %}`) therefore counts as a dependency. Local variables introduced by `for` (`item`, `loop`), `set`, and `with` are excluded from roots and paths inside their scope, while the collection, condition, and right-hand expressions that feed them are still inspected. A `set` inside an `if` branch stays local to that branch; it merges into the enclosing scope only when every branch assigns it (an absent `else` counts as an empty branch). An `elif` condition is inspected with the enclosing locals, not with assignments from earlier branches. A `for` loop's `else` branch keeps its own copy of the enclosing locals, so a `set` there never hides a field reference after the loop. Any other tag, or a tag whose arguments cannot be parsed, raises `Templating::Error` — shared `display_name` / `search` templates are rejected instead of skipping the check. The runtime leak guard also fails closed on this error: a stored template that cannot be inspected counts as leaking and is redacted or omitted on read paths.
- **Arrays render Python-style.** `{{ tags }}` prints `['a', 'b']` — use `{{ tags | join(', ') }}` for a readable list.
- **Autoescape must be disabled by constant, not by flag.** Crinja 0.9.0 ships an inverted `config.autoescape = Bool` setter: `false` turns autoescape ON, and every string printed from a template then goes through `HTML.escape` (`'` → `&#39;`). The engine assigns `Crinja::Config::Autoescape::DISABLED` directly; do not replace it with the Bool setter.
- **Global function names shadow fields.** A field named `range` (or `dict`, `namespace`, …) is unreachable as a bare variable because Crinja resolves globals first.

## Example

```yaml
# doctype definition (abridged)
display_name: "{{ first_name }} {{ last_name }}"
search: "{{ first_name }} {{ last_name }} {{ email }}"
```

```
content: {"first_name": "Ada", "last_name": "Lovelace"}
→ display_name: "Ada Lovelace"
→ search:       "Ada Lovelace ada@facet.local"
```
