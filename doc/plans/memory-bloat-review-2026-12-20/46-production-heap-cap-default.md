# MB-46 — Cap the production heap by default

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `src/config.cr:277-294` defines `memory.max_heap_mb = 0` as an unbounded Boehm heap.
- `docker/config.production.example.yml:137-143` ships that zero value in the production template.
- `docker/backend-entrypoint.sh:43-60` exports a cap only when the configured value is positive.
- `doc/ops/kubernetes.md:35-55` explains the cap and the need for non-heap headroom.
- `doc/ops/kubernetes.md:93-95` gives an existing safeguard: a 512 MiB heap cap below a 768 MiB pod limit.

## Memory risk
- Without an explicit environment override, the default production render gives no heap ceiling.
- Cache and queue growth can then consume memory until the container limit stops the process.
- A heap cap alone is insufficient because sockets, stacks, and native libraries need headroom.

## Fix plan
1. Set a reviewed, non-zero `memory.max_heap_mb` in the production example.
2. Document the sizing rule and keep the pod memory limit above the heap cap.
3. Preserve the explicit `GC_MAXIMUM_HEAP_SIZE` override.
4. Leave development and test defaults unchanged unless their owners request a cap.

## Acceptance tests
- Parse the production example and assert a positive heap cap.
- Run the entrypoint and assert the correct byte value in `GC_MAXIMUM_HEAP_SIZE`.
- Assert that an explicit environment cap still wins.
- Assert that the Kubernetes example keeps its pod limit above the heap cap.
- Assert that the heap gauge reports the same effective cap as the process environment.
