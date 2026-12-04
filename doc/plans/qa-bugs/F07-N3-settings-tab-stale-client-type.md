# F07-N3 — Settings tab stale after REST client_type flip

- **Severity:** ⚪ low
- **Class:** stale cache
- **Verdict:** PARTIAL
- **Verified against:** branch `0.2.6` @ `a316357a` (source review, read-only)
- **Source:** `frontend/src/routes/Configure/apps/[slug]/+layout.ts:48`, `frontend/src/lib/datasource/DocumentDataSource.ts:125-134`, `frontend/src/lib/components/features/apps/AppSettingsForm.svelte:111-121,217-221`

## Reported problem

Flipping `app.App` public→confidential through REST leaves the app's Settings
tab showing a `Document validation failed — client_type invalid format` banner
and no API-key section until `client_type` is re-saved on the tab.

## Verification

The staleness is real. The app detail layout load reads the document with
`apps.doc(id).show()` (`+layout.ts:48`). `ConcreteDocumentRef.show`
(`DocumentDataSource.ts:125-134`) serves from `documentShowCache`, a 60 s TTL
cache. Only the ref's own mutation paths (`update`/`delete`/`action`/…) call
`documentShowCache.invalidate`; an out-of-band REST flip does not. So
`invalidateAll()` re-runs the load into the still-warm cache and the tab keeps
the pre-flip `client_type`. `AppSettingsForm`'s effect
(`AppSettingsForm.svelte:111-121`) seeds `draft.clientType` from that stale
`app`, so `isConfidential` (`:217-221`) stays false and the API-key section
stays hidden until a tab save invalidates the cache.

The banner is not explained by the source. `client_type` is an enum with values
`public` and `confidential` (`data/seeds/app.App/definition.yml:36-44`), and the
`app.App` Lua hooks (`data/seeds/app.App/script.lua`) do not validate
`client_type`. A flip to `confidential` is a valid value, so no
`validation_invalid_format` error should arise from it.

## Assessment

The stale-tab half is a real defect: an external mutation leaves the show cache
warm, and the tab renders pre-flip state for up to 60 s. The reported banner is
not reproducible from the source and is likely a separate observation. Severity
stays low (self-heals on the TTL or a tab save).

## Next action

Invalidate the app's show-cache entry when the tab regains focus or on a
`visibilitychange`/route re-entry, or drop the cache on `invalidateAll`. Do not
chase the banner without a repro.
