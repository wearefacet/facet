# MB-51 — Bound the template compile cache

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/templating/engine.cr:13-15` holds one process-wide source-to-template hash.
- `src/templating/engine.cr:68-81` uses the full source string as the key and stores every successful compile.
- No eviction appears in `src/templating/engine.cr:47-83`.
- `src/doctype/validation.cr:664-669` compiles templates during authoring validation.
- `src/document/display_name.cr:113-120` compiles or fetches templates during document rendering.
- The mutex at `src/templating/engine.cr:68-82` serializes access, but does not bound memory.

## Memory risk
- Every distinct valid source retains its source string and compiled template for the process lifetime.
- Validation and rendering can add entries through different call paths.
- Changed templates leave the older source and compiled tree cached.

## Fix plan
1. Add a configured entry-count and source-byte capacity.
2. Evict the least-recently-used compiled template when either capacity is exceeded.
3. Keep failed compiles out of the cache.
4. Retain the existing mutex and compile-on-miss behavior after eviction.

## Acceptance tests
- Compile more unique sources than the count cap and assert LRU eviction.
- Exceed the source-byte cap with fewer entries and assert the byte bound.
- Compile the same source twice and assert only one compile before eviction.
- Verify correct recompilation and rendering after an eviction.
- Assert that invalid sources do not grow the cache.
- Exercise both validation and display-name rendering under concurrent access.
