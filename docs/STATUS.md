# Status

Last updated: 2026-08-14

## Current focus

Discard / GC stranded warm sandboxes; then Phase 3 (users / API keys,
caps, GC).

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Tracked hwfl JSON `Either` encode/decode and `PauseAwaitingAgent`:
  HTTP `extend` for `awaiting_extend`; `mock-agent` provider for CI
- `GET /runs/:id/workspace`: read-only pack of the warm sandbox
  (no tip promotion); 409 `sandbox_not_warm` when cold
- HTTP choose / reply: Bridge + Runs + API; pause fields /
  `choice_options`; fixtures `run-choose` / `run-chat`
- Pause statuses for choice/ask; SSE `choice_options`; resume/step
  conflicts point at choose/reply
- `HWFL_SERVER_LLM_DUMP`; public-repo hygiene; separate test Postgres;
  revision file browse; tip-before-teardown; Phase 1–2

## Blockers

None. Existing Postgres volumes: `ensureSchema` rewrites
`runs_status_check` to include `awaiting_extend`; wipe still needed if
an older CHECK cannot be dropped.

## Next up

1. Discard / GC stranded warm sandboxes
2. Phase 3: Users / API keys, caps, GC

## Deferred

- Upload archive normalize (strip wrapper dir / macOS junk)
- Lone-module revisions (server expects `project.json` at archive root;
  hwfl CLI lone `.md` examples need a thin project wrapper)
- Async choose/reply/approve/extend job kinds (HTTP sync for now)
- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
