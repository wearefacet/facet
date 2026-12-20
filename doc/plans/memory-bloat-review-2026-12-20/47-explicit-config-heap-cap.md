# MB-47 — Apply heap caps from explicit config files

**Severity**: High
**Status**: Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- `docker/backend-entrypoint.sh:21-37` sets `CONFIG_PATH` to the default file even when `FACET_CONFIG_FILE` is set.
- The explicit-file branch skips rendering but does not change `CONFIG_PATH`.
- `docker/backend-entrypoint.sh:50-60` reads the heap cap from that default `CONFIG_PATH`.
- `src/config.cr:599-613` makes the application load the explicit `FACET_CONFIG_FILE` path.
- `src/http/metrics_route.cr:106-124` prefers the environment cap and then falls back to the application YAML value.

## Memory risk
- The entrypoint can omit a cap that the explicit application file requests.
- Boehm then runs without that cap.
- The gauge can report the YAML cap even though the process did not receive it.

## Fix plan
1. Resolve `CONFIG_PATH` from `FACET_CONFIG_FILE` when that variable is set.
2. Use that same path for the heap read. Preserve the explicit-file render skip.
3. Keep the default-path behavior and the explicit environment-cap override unchanged.
4. Log the resolved file and effective cap at boot. Keep an explicit environment override distinct from the YAML value.

## Acceptance tests
- Use different caps in the default and explicit files. Assert that the explicit file wins.
- Assert that the exported byte value and heap gauge match the explicit file.
- Verify default-path rendering and heap export without `FACET_CONFIG_FILE`.
- Verify that an explicit `GC_MAXIMUM_HEAP_SIZE` still wins over both files.
- Verify that a missing explicit file still fails boot.
