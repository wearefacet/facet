# F05-N4 — misleading 422 on refresh with delivery mismatch

- **Severity:** ⚪ low
- **Class:** misleading error text
- **Verdict:** PARTIAL
- **Verified against:** branch `0.2.6` @ `a316357a` (source review, read-only)
- **Source:** `src/iam/refresh.cr:55-68`, `src/iam/refresh.cr:180-188`, `src/iam/redis_session.cr:215-219`, `spec/iam/refresh_spec.cr:199-284`

## Reported problem

Refreshing a revoked session with the wrong delivery mode answers `422 "Token delivery mismatch"` (the mode gate runs before the session lookup); the session is gone — the honest answer is the revocation/expiry `401`. The fail direction is correct, but the text misleads.

## Verification

The claim is partly wrong. The refresh flow loads the session first (`src/iam/refresh.cr:56`) and answers `401 "Session expired or not found"` when it is nil (`src/iam/refresh.cr:58`). The delivery-mode gate runs after (`src/iam/refresh.cr:66`). So a revoked (deleted) session answers `401`, not `422`. The report's claim "the mode gate runs before the session lookup" is wrong.

The mode gate DOES run before the reuse detection (`src/iam/refresh.cr:71`). So a stale `refresh_id` presented with the wrong delivery mode answers `422` instead of `401 "Session revoked due to token reuse"`. The `422`-instead-of-`401` behavior is real, but only for a stale refresh token (the session still exists), not for a deleted session.

## Assessment

Partial. The misleading-`422` behavior is real for a stale refresh token, but the report's root cause ("before the session lookup") and "the session is gone" are wrong. The fail direction is correct. Low severity.

## Next action

Run the reuse detection before the delivery-mode gate, or name the revocation in the `422` text. Low priority.

## Resolution

Fixed on branch `0.2.6` (`ec75f10`). Reuse detection now runs before the delivery-mode gate in `Facet::IAM::Refresh.call`: a stale refresh id answers `401 "Session revoked due to token reuse"` (and deletes the session) whatever the request's delivery mode. The app-session refusal stays first, so an app session is still left intact for the OAuth refresh path. A non-stale mismatch still answers `422` and rotates nothing (B-278). Covered by `spec/iam/refresh_spec.cr` — "answers 401 (reuse) to a stale refresh id even with the wrong delivery mode".
