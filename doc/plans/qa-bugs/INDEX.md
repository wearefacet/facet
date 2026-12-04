# QA bugs — F-series full re-run (2026-12-04)

One file per **open** finding. Each file records the finding as filed and its
verification against the envelope commit under test (source review, read-only).
F-IDs are provisional per sweep; triage to B-IDs is not done. The source
scenario evidence lives in the external QA repo
(`scenarios/feature-coverage/F0x-*/evidence/`).

## Sweep 2026-12-04 — full F01→F10 re-run against branch `0.2.6` @ `a316357a`

Full re-run of every step of every F-series brief (F01→F10), browser-first with
REST/CLI arrangement. The report carried 28 open findings (15 numbered + 13
minor).

The 16 findings whose fix landed on `0.2.6` were verified against the code and
the specs, and their files were removed — see **Resolved** below. The 6 INFIRMED
findings (F07-04, F10-N1, F10-07, F05-N2, F02-N2, F08-N1) did not reproduce as
filed and their files were removed too. The files kept here are the findings
that still need attention — a real defect with no fix.

### Open findings

| ID | Sev | Verdict | Finding | Note |
|---|---|---|---|---|
| F06-N1 | ⚪ | PARTIAL | App service key silently fail-closed on grant∩role mismatch | The fail-closed `401` is real; "nothing is logged" is wrong — a WARN names the missing action. The issuance gate still refuses only an empty intersection. |
| F07-N3 | ⚪ | PARTIAL | Settings tab stale after REST `client_type` flip | The 60 s show-cache staleness is real; the `client_type invalid format` banner is not explained by the source. |
| F10-08 | ⚪ | CONFIRMED | Scoped personal-view create 403s on the nested route | Real, but the root cause is a frontend/backend permission-path mismatch, not the scope grammar. |
| F10-N5 | ⚪ | PARTIAL | Floating Assistant dock intercepts page clicks | The window intercepts clicks inside its opaque rectangle, but there is no transparent overlay outside its chrome. |

### Resolved — files removed after verification

| ID | Fix commit |
|---|---|
| F01-N2 | `da63afc` |
| F02-05 | `371493a` |
| F02-N1 | `88dc6ac` |
| F05-N1 | `3360904` |
| F05-N4 | `ec75f10` |
| F06-02 | `980e516` |
| F06-03 | `827a77e` |
| F07-02 | `ecfe713` |
| F07-N2 | `b56536b` |
| F07-N4 | `4180a35` |
| F08-02 | `06a965c` |
| F08-03 | `65cacfd` |
| F08-N2 | `8dbea77` |
| F09-04 | `b8a5635` |
| F09-06 | `f024178` |
| F10-N2 | `b96d92f` |
