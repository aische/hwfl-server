# Status

Last updated: 2026-07-18

## Current focus

Phase 2 complete (Observer → SSE, job queue, idle sandbox TTL).
Next: Phase 3 (Users / API keys, caps, GC).

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Phase 2: ObserverBus + `GET /runs/:id/events` (WAI SSE); async
  `POST /runs` via Postgres jobs (`SKIP LOCKED`); idle sandbox TTL +
  rehydrate on continue; `simple` provider name supported
- Phase 1: Cold inspect — meta / spans / redacted snapshot / show
- Phase 1: Sync `POST /runs` (mock) + approve/resume; warm sandbox
- Phase 1: Workspace CRUD + tip upload/download
- Phase 1: Workflow CRUD + revision import + revision `check`
- Phase 0 skeleton; hasql + hasql-pool

## Blockers

None.

## Next up

1. Phase 3: Users / API keys, caps, GC
2. Phase 4: In-product revision editing; lab experiment routes

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
- Async resume/approve job kinds (HTTP sync for now; table supports them)
