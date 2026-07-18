# Status

Last updated: 2026-07-18

## Current focus

Phase 1 sync run loop. Workflow + revision upload/import APIs are done.
Next: workspace tip upload, then sync `POST /runs` (mock) + approve/resume.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Phase 1 (partial): Workflow CRUD + revision import (fixture / local_path /
  octet-stream upload) + revision `check` via `driverCheck`
- Phase 0 skeleton; hasql + hasql-pool

## Blockers

None.

## Next up

1. Phase 1: Workspace + tip upload
2. Phase 1: Sync `POST /runs` (mock) + approve/resume
3. Phase 1: Cold inspect (meta, spans, redacted snapshot/show)

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
