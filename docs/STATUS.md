# Status

Last updated: 2026-07-19

## Current focus

HTTP choose / reply for hwfl human gates (`awaiting_choice` /
`awaiting_input`). Mirror existing approve path; then Phase 3 / sandbox GC.

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Pause statuses for choice/ask (`awaiting_choice` / `awaiting_input`),
  SSE `choice_options`, resume/step conflicts; choose/reply HTTP still open
- `HWFL_SERVER_LLM_DUMP`; public-repo hygiene; separate test Postgres;
  revision file browse; tip-before-teardown; Phase 1–2

## Blockers

None. Existing Postgres volumes need wipe/re-apply for new run statuses
(`awaiting_choice`, `awaiting_input`) in `runs_status_check`.

## Next up

1. Wire `POST …/choose` + `POST …/reply` (see [TASKS.md](TASKS.md))
2. Discard / GC stranded warm sandboxes
3. Phase 3: Users / API keys, caps, GC

## Deferred

- Upload archive normalize (strip wrapper dir / macOS junk)
- Lone-module revisions (server expects `project.json` at archive root;
  hwfl CLI lone `.md` examples need a thin project wrapper)
- Async choose/reply/approve job kinds (HTTP sync for now)
- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
