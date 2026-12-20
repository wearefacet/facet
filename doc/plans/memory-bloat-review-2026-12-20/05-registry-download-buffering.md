# MB-05 — Stream registry downloads to bounded temporary files

**Severity:** High
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/package/registry.cr:125-140` assigns the archive response to `body`.
  It hashes that complete `String` before writing it to a tempfile.
- `src/package/registry.cr:135-146` fetches the signature while the archive body remains in scope.
- `src/package/registry.cr:157-163` returns a complete README `String`.
- `src/package/registry.cr:86-95` uses the same transport for the registry index and its signature.
- `src/package/registry.cr:266-309` applies `packages.max_bytes` to each response.
  `read_capped` still builds a complete `String`.
- `src/package/config.cr:32-35` sets that shared cap to 250 MiB.

## Memory risk
- One archive download can hold a cap-sized string before hashing and spooling.
- The archive and signature allocations can overlap during verification.
- Index parsing adds a complete JSON object graph.
- The same large cap applies to README and index responses.

## Fix plan
1. Stream the archive response into a tempfile with a fixed-size buffer.
2. Update SHA-256 during the copy. Enforce the byte cap during the copy.
3. Verify the signature from the spooled file. Delete the file on every failure.
4. Give index, signature, and README responses separate smaller caps.
5. Parse the index incrementally or bound its complete representation.

## Acceptance tests
- An oversized archive stops during transfer and leaves no tempfile.
- Hash and signature failures still refuse the package and clean up.
- A valid archive produces the same digest, signature decision, and bytes.
- Oversized index, signature, and README responses meet their own caps.
- A large valid archive does not require a cap-sized response `String` in the Crystal heap.
- HTTP errors and timeouts retain their current status mapping.
