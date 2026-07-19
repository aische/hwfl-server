# Status

Last updated: 2026-07-19

## Current focus

Phase 3: Users / API keys, caps, GC. Optional follow-up: discard/GC of
stranded warm sandboxes left when tip pack fails or the process crashes.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Revision file browse: `GET …/revisions/:id/files` + `…/files/*path`
  (mirror of tip browse; includes `entry_path` in list response)
- Tip-before-teardown: terminal runs pack workspace → tip (+ exclude
  `.hwfl/`), set `result_workspace_tip_id` / `current_tip_id`, then tear
  down; keep sandbox if pack/DB fails
- Global `HWFL_SERVER_MODEL_CATALOG` with revision-local override
- UI gaps: workspaces list, tip browse, `POST /runs/:id/step`
- Phase 2: ObserverBus + SSE; async runs; idle sandbox TTL
- Phase 1: Cold inspect; sync runs; tips; workflow CRUD + check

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
