# Status

Last updated: 2026-07-19

## Current focus

Phase 3: Users / API keys, caps, GC. Optional follow-up: discard/GC of
stranded warm sandboxes left when tip pack fails or the process crashes.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- `HWFL_SERVER_LLM_DUMP` + pause statuses for hwfl choice/ask (compile
  fix for `mkSimpleProvider`; choose/reply HTTP still open)
- Public-repo hygiene; separate test Postgres; revision file browse;
  tip-before-teardown; global model catalog; UI gaps; Phase 1–2

## Blockers

None. Existing Postgres volumes need wipe/re-apply for new run statuses
(`awaiting_choice`, `awaiting_input`) in `runs_status_check`.

## Next up

1. HTTP choose / reply (`driverChoose` / `driverReply`) for human gates
2. Discard / GC stranded warm sandboxes
3. Phase 3: Users / API keys, caps, GC

## Deferred

- Upload archive normalize (strip wrapper dir / macOS junk)
- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
- Async resume/approve/step job kinds (HTTP sync for now)
