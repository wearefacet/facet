# QB-10 — Longtext markdown images: full-screen view

- **Issue:** `06H2QACQ9MW62B4MMQB9FTREM3`
- **Status:** DONE (2026-11-30)
- **Severity:** low (UX enhancement)
- **Verified against:** HEAD `a5bf798`, branch `0.2.5`

## Reported problem

In a longtext / markdown field, an embedded image (`![](urn:facet:artifact:…)`) only offers an icon
to see the alt text. There is no way to view the image itself full size. Expected: a "show/enlarge"
icon on the rendered image, or click-the-image opens it full page.

## Verification

Longtext is rendered by `frontend/src/lib/components/primitives/content/Milkdown.svelte` (the
Milkdown/Crepe editor). Images are inserted as Crepe `ImageBlock` nodes
(`featureConfigs[Crepe.Feature.ImageBlock]`, ~line 854), with `proxyDomURL: resolveArtifactUrl` to
load artifact URNs through the download gateway.

There is **no** full-size / lightbox affordance on an image block. The only related click handling
is for **artifact capsules** (links, not images): a readonly click delegate opens
`artifactDownloadUrl(id)` in a new tab (`onClick`, ~line 1011). That path applies to capsule links,
not to the `ImageBlock` node.

`Markdown.svelte`'s `fullscreen` mode is the **editor** expand (a fixed overlay containing the
toolbar + active view), not an image viewer.

So the report is accurate: a rendered image has no enlarge/view affordance.

## Assessment

Confirmed. Not implemented.

## Resolution

Implemented a lightbox in `Milkdown.svelte`. The readonly click delegate now checks for an
image-block `<img>` first: a click opens a fixed overlay (the shared `fullscreen-overlay` scrim +
`fullscreen-panel` shell, `expandable` for Escape) that shows the same gateway src at full size,
with a close button and the alt text as caption. Edit-mode clicks are unchanged (the guard
`if (!isReadonly) return` runs before any branch). The `Markdown.stories.svelte` story
"Preview — click an image opens the full-size lightbox" asserts the overlay opens on click and
closes on Escape. Documented in `doc/frontend/markdown-editor.md`.

## Next action

- Add a lightbox. The cleanest place is a click handler on the `ImageBlock` node view in
  `Milkdown.svelte`: a click on an image opens the artifact at full size in a fixed overlay (reuse
  the `expandable` helper and the `.fullscreen-overlay` shell already used by `Markdown.svelte`).
- Reuse `resolveArtifactUrl` / `artifactDownloadUrl` so the full-size source is the same gateway URL.
- Keep edit-mode clicks for the caret; only readonly surfaces open the lightbox (mirror the capsule
  `onClick` guard `if (!isReadonly) return`).
- Add a story in `Markdown.stories.svelte` asserting a click on an image in preview mode opens the
  overlay.
