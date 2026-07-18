# Status

Last updated: 2026-07-18

## Current focus

Phase 1 sync run loop. Workflow/revision and workspace/tip APIs are done.
Next: sync `POST /runs` (mock) + approve/resume, then cold inspect.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Phase 1: Workspace CRUD + tip upload/download (empty tip = null current)
- Phase 1: Workflow CRUD + revision import + revision `check`
- Phase 0 skeleton; hasql + hasql-pool

## Blockers

None.

## Next up

1. Phase 1: Sync `POST /runs` (mock) + approve/resume
2. Phase 1: Cold inspect (meta, spans, redacted snapshot/show)
3. Phase 2: Observer → SSE + job queue + idle sandbox TTL

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
