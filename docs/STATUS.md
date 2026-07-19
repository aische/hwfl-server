# Status

Last updated: 2026-07-19

## Current focus

Phase 3: Users / API keys, caps, GC. Optional follow-up: discard/GC of
stranded warm sandboxes left when tip pack fails or the process crashes.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Public-repo hygiene: `license-file: LICENSE`; README / hwfl-reference
  point at https://github.com/aische/hwfl (sibling path dep, no Hackage)
- Separate Postgres DB for tests (`hwfl_server_test`); truncate per
  `withTestDb` so `cabal test` cannot pollute server data
- Revision file browse: `GET …/revisions/:id/files` + `…/files/*path`
- Tip-before-teardown; global model catalog; UI gaps; Phase 1–2

## Blockers

None.

## Next up

1. Discard / GC stranded warm sandboxes (operator discard or sweeper)
2. Phase 3: Users / API keys, caps, GC
3. Phase 4 + optional (see TASKS)

## Deferred

- Upload archive normalize (strip wrapper dir / macOS junk)
- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
- Async resume/approve/step job kinds (HTTP sync for now)
