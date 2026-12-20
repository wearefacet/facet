# MB-44 — Bound every database pool

**Severity**: High
**Status**: Held for user input; no implementation remains for this item.

**Held decision:** Approve finite database-pool defaults, including whether pool roles need different values.

## Evidence
- `lib/db/src/db/pool.cr:7-25` defines `max_pool_size = 0` as no maximum.
- `src/database.cr:286-295` opens the back-compat pool with plain `DB.open(url)`.
- `src/database/cluster_config.cr:22-40` makes cluster pool sizes optional.
- `src/database.cr:495-512` returns plain `DB.open(url)` when all sizing options are nil.
- `src/database.cr:317-347` uses that path for primary and read-only cluster pools.
- `docker/config.production.example.yml:123-129` sets only a statement timeout.
- Replica poll pools already have a maximum of one at `src/database.cr:356-358`.

## Memory risk
- An omitted pool maximum allows concurrent work to open an unbounded number of connections.
- Each connection adds socket, buffer, and driver state to the process.
- A statement timeout limits query duration. It does not limit the connection count.

## Fix plan
1. Require a positive maximum for every server pool.
2. Apply a reviewed finite default when back-compat or cluster config omits the maximum.
3. Preserve explicit valid overrides. Reject negative values and an initial size above the maximum.
4. Document the new default and the migration effect on existing configuration.

## Acceptance tests
- Open back-compat and cluster pools without sizing keys and assert finite maximums.
- Cover primary, same-URL read-only, and true-replica pools.
- Assert that valid explicit overrides still win.
- Reject zero, negative, and inconsistent pool sizes at config validation.
- Assert that statement-timeout behavior and the one-connection poll-pool safeguard remain unchanged.
