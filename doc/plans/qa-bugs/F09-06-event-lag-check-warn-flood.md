# F09-06 — `event_lag_check` cron floods WARN logs on healthy idle stacks

- **Severity:** ⚪ minor
- **Class:** alert fabrication — false positive
- **Verdict:** CONFIRMED
- **Verified against:** branch `0.2.6` @ `a316357a` (source review, read-only)
- **Source:** `src/cron/event_lag_check.cr:130-133`, `src/cron/event_lag_check.cr:159-169`, `src/cron/event_lag_check.cr:41-53`

## Reported problem

On a fresh, idle, healthy stack the lag check logs many WARN lines with
`lag=0` and `reason=age`, using an epoch-scale age (~57 years). The age comes
from a `last-delivered-id` of `0-0` (never delivered), which parses as epoch.
The code comment says `age_seconds` should be nil for an empty stream, but the
empty-stream case is not treated as nil.

## Verification

The claim holds.

- `age_seconds` returns nil only when `last_delivered` is nil or `id_ms` is nil
  (`src/cron/event_lag_check.cr:159-164`).
- `id_ms("0-0")` returns `0` — a probe confirms it. So `age` becomes
  `now_ms // 1000`, about 1.79e9 seconds for 2026.
- `over_age` is `retention_seconds > 0 && !age.nil? && age > age_threshold`
  (`src/cron/event_lag_check.cr:132`). With `age_threshold = 480` (80% of the
  default 600 s), the epoch age always exceeds it.
- `over_count` is `lag > warn_entries`; with `lag = 0` it is false. The warn
  still fires because `over_age` is true (`src/cron/event_lag_check.cr:133`).

A group created with `$` on an empty stream (the boot case for every
subscriber) has `last-delivered-id = 0-0`, so every such group warns on an idle
stack. The comment at `src/cron/event_lag_check.cr:42-44` states `age_seconds`
is nil "when the group's `last-delivered-id` could not be read (or the stream
is empty)" — the code does not implement the empty-stream half.

## Assessment

A real defect. The age check is meaningless for a group that has never
delivered (`lag = 0` means nothing is pending, so nothing can be lost). The
warn is a false positive that erodes trust in the one cron that exists to warn.
Severity is minor (log noise only). The report's file:line and root cause are
correct.

## Next action

In `age_seconds`, treat a `last-delivered-id` of `0-0` (millisecond component
`0`) as nil, or skip the age branch when the group has never delivered. This
matches the documented contract.
