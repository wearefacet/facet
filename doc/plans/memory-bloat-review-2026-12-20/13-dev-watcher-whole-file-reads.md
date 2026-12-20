# MB-13 — Stream development watcher fingerprint reads

**Severity:** Low
**Status:** Draft — confirmed by static source review on 2026-12-20; no code changed.

## Evidence
- Development-only: `src/dev/domain_watcher.cr:136-142` refuses the watcher in production.
- `src/main.cr:567-576` starts it only when the environment guard and dev config allow it.
- `src/dev/domain_watcher.cr:343-358` fingerprints every file under a development tree.
- `src/dev/domain_watcher.cr:350-356` calls `File.read` for each file before updating SHA-256.
- `src/dev/domain_watcher.cr:352-356` also sorts the complete glob result before reading files.

## Memory risk
- One large source file is loaded into memory in full for each fingerprint.
- Peak content memory grows with the largest file, not with a fixed buffer.
- The sorted glob separately retains every path in the development tree.
- This issue is development-only. Production does not start this watcher.

## Fix plan
1. Open each file and hash it through a fixed-size byte buffer.
2. Preserve the ordered relative-path, size, content, and newline hash input.
3. Keep the existing content-addressed fingerprint behavior.
4. Leave the production boot guard unchanged.
5. Treat sorted path materialization as a separate follow-up if dev trees grow.

## Acceptance tests
- Fingerprints remain identical for the same nested file tree.
- A content change within one mtime tick still changes the fingerprint.
- A large file is hashed with bounded buffer memory.
- Unreadable files keep their current failure behavior.
- Production boot still refuses to start the watcher.
