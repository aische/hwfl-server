# Status

Last updated: 2026-07-18

## Current focus

Archive workspace tip **before** sandbox tear-down on terminal runs
(so generated trees survive and are downloadable). Then Phase 3.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Global `HWFL_SERVER_MODEL_CATALOG` with revision-local override
- UI gaps: workspaces list, tip browse, `POST /runs/:id/step`
- Phase 2: ObserverBus + SSE; async runs; idle sandbox TTL
- Phase 1: Cold inspect; sync runs; tips; workflow CRUD + check

## Blockers

None. Gap: terminal runs delete the sandbox without packing a tip.

## Next up

1. Tip-before-teardown (`finalizeOutcome` / `finalizeDriverError`); keep
   sandbox if pack fails; follow-up: discard stalled sandboxes
2. Phase 3: Users / API keys, caps, GC
3. Phase 4 + optional (see TASKS)

## Deferred

- Upload archive normalize (strip wrapper dir / macOS junk)
- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
- Async resume/approve/step job kinds (HTTP sync for now)
