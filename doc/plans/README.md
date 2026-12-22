# Doc plans index

Plans are temporary. A plan retires into the docs it produced.

| Plan                                                                        | Topic                                          |
| --------------------------------------------------------------------------- | ---------------------------------------------- |
| [`artifact-variants.md`](artifact-variants.md)                              | Artifact variants — backend-generated renditions in the flat `artifacts` table (draft — decisions D1–D9 in §8) |
| [`db-per-domain-placement.md`](db-per-domain-placement.md)                  | Per-domain database placement (phase target 2)  |
| [`docker-install.md`](docker-install.md)                            | One-command Docker install (dev machines)       |
| [`domain-restore.md`](domain-restore.md)                            | Restore a dropped domain — `Domain::Restore` feasibility study (draft — seven open decisions in §8) |
| [`longtext-mermaid.md`](longtext-mermaid.md)                                | Mermaid diagrams in longtext markdown (planned — the skill corpus already documents the behaviour) |
| [`lua-domain-authority.md`](lua-domain-authority.md)              | Lua domain authority — identity, G3/G4, and platform scripts (draft — D1/D8/D11/D15/D17 open) |
| [`marketplace-v1.md`](marketplace-v1.md)                            | Marketplace v1 — installable packages (shipped in `0.2.7` — see the status line) |
| [`memory-bloat-review-2026-12-20/`](memory-bloat-review-2026-12-20/README.md) | Memory bounds audit — 58 draft issue plans (static review 2026-12-20) |
| [`passkey-mfa-channel.md`](passkey-mfa-channel.md)                          | Passkey (WebAuthn) as an MFA channel — feasibility study, five open decisions in §8 |
| [`portable-domains.md`](portable-domains.md)                        | Bulk documents in portable-domain import/export (implemented in `0.2.7`) |
| [`unified-document-access.md`](unified-document-access.md)      | Unified document access and CRUD (revised draft — F01 merged in `b5c174c8`; unblocked fixes implemented locally on 2026-12-21; policy decisions open) |
| [`unified-predicate-compiler.md`](unified-predicate-compiler.md)    | One predicate compiler — collection filters, RBAC scopes, and context sets (implemented in `0.2.7` — retired into [`backend/filter-set.md`](../backend/filter-set.md) and [`backend/rbac.md`](../backend/rbac.md)) |

Retired plans (implemented 2026-10/11, removed 2026-11-07): webhook SSRF rules → [`backend/webhook.md`](../backend/webhook.md); reference chips → [`frontend/markdown-editor.md`](../frontend/markdown-editor.md); `@facetapp/sdk` / `@facetapp/chat` → [`packages/`](../packages/); B-83 tool-trace, Run 35 F03 fixes — shipped, no doc.

The code quality and dedup pass (implemented 2026-09-28, removed 2026-11-17) produced shared helpers that the concern docs describe: `HTTP::Helpers.require_csrf` and the `HTTP::Helpers`/`HTTP::Gates` split (`backend/http-layer.md`), and `Doctype::DefinitionGate` with its version gate (`backend/doctype-system.md`).

The markdown inline-references plan (implemented and green 2026-10-31, removed 2026-11-08) retired into [`frontend/markdown-editor.md`](../frontend/markdown-editor.md), [`frontend/sidecar-panel.md`](../frontend/sidecar-panel.md), [`backend/notifications.md`](../backend/notifications.md), [`backend/links.md`](../backend/links.md), and [`backend/search.md`](../backend/search.md). One open question survives it: should a mention grant the mentioned account read access to the host document? Today the `comment_mention` notification fires regardless of host read access, and its title carries the host display name — the plan's decision D3 accepted the leak.

The documentation-website plan (implemented, removed 2026-12-06) retired into [`documentation.md`](../documentation.md) and [`site-docs.md`](../site-docs.md); the site itself lives in `site-docs/`.

The QA verification plans (the F-series naive sweeps of 2026-11-17 through 2026-11-20, and the 2026-11-30 `quality-assurance` issue re-verification) retired on 2026-12-02: each finding now lives on its `quality-assurance.Issue` triage comments, and the implemented fixes retired into the concern docs (`backend/domain-grants.md`, `backend/replication.md`, `frontend/access-accounts.md`).

The 2026-12-08 F-series full re-run against `0.2.7` (six findings, fixed 2026-12-11) retired on 2026-12-11: the fixes retired into [`backend/import-export.md`](../backend/import-export.md), [`backend/search.md`](../backend/search.md), [`backend/http-layer.md`](../backend/http-layer.md), [`backend/doctype-system.md`](../backend/doctype-system.md), [`frontend/document-view.md`](../frontend/document-view.md), and [`backend/rbac.md`](../backend/rbac.md).

The E2E program plans are implemented; the harness and the scenario suite they produced are documented in [`e2e/README.md`](../../e2e/README.md).

The agent-friendly auth plan (implemented 2026-12-14, no file — the brief lived outside the repo) retired into [`backend/oauth.md`](../backend/oauth.md) → Device authorization grant, [`backend/cli.md`](../backend/cli.md) → `keys:create`, [`backend/iam.md`](../backend/iam.md), and [`packages/cli.md`](../packages/cli.md); the user-facing recipes live in [`packages/cli/README.md`](../../packages/cli/README.md) → Using the CLI from an agent.
