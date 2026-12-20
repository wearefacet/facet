# MB-50 — Evict OIDC discovery cache entries

**Severity**: Medium
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/iam/oidc/discovery.cr:165-168` keys endpoint and JWKS maps by issuer.
- `src/iam/oidc/discovery.cr:181-223` expires an entry only during a read of that issuer.
- `src/iam/oidc/discovery.cr:170-176` provides `reset!`, but marks it as spec-only.
- `src/event/subscriber/oidc_provider_cache.cr:40-46` calls only `ProviderStore.invalidate`.
- `src/iam/oidc/provider_store.cr:136-141` shows that this invalidation clears only the provider-list cache.
- The unknown-`kid` forced refresh at `src/iam/oidc/discovery.cr:199-223` is an existing correctness safeguard.

## Memory risk
- A removed issuer can leave endpoint and JWKS entries after its provider mutation.
- Untouched entries can remain past the 300-second TTL.
- Neither issuer map has a capacity bound or a global expiry sweep.

## Fix plan
1. Invalidate both discovery maps on every provider mutation. Use per-issuer deletion when the event supplies it.
2. Add an issuer-count bound with LRU eviction.
3. Add periodic expiry for untouched endpoint and JWKS entries.
4. Preserve the single forced JWKS refresh for an unknown `kid`.

## Acceptance tests
- Publish a provider update and delete. Assert that both discovery maps are invalidated.
- Remove a provider and assert that its issuer entries do not remain reachable.
- Expire an untouched issuer and assert that the sweep removes both entry types.
- Fill the cache past its issuer cap and assert LRU eviction.
- Verify that an unknown `kid` still causes exactly one forced JWKS refresh.
