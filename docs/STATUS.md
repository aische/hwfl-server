# Status

Last updated: 2026-07-18

## Current focus

Phase 1 complete for sync runs + cold inspect.
Next: Phase 2 (Observer → SSE + job queue + idle sandbox TTL).

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Phase 1: Cold inspect — meta / spans / redacted snapshot / show (warm + cold)
- Phase 1: Sync `POST /runs` (mock) + approve/resume; warm sandbox keep/tear-down
- Phase 1: Workspace CRUD + tip upload/download (empty tip = null current)
- Phase 1: Workflow CRUD + revision import + revision `check`
- Phase 0 skeleton; hasql + hasql-pool

## Blockers

None.

## Next up

1. Phase 2: Observer → SSE + job queue + idle sandbox TTL
2. Phase 3: Users / API keys, caps, GC

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
