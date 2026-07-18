# Status

Last updated: 2026-07-18

## Current focus

Phase 0 skeleton is in place. Next: Phase 1 sync run loop (workflow /
revision upload, workspace tip, `POST /runs` mock, approve/resume, cold
inspect).

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Phase 0: Cabal package + path dep on `../hwfl`
- Config, `DATA_ROOT`, health/ready, bearer auth
- `sql/schema.sql` + seed default tenant (wipe/re-apply)
- Local FS BlobStore + sandbox materialize (tar ↔ blobs)
- `POST /api/v1/check` fixture → `driverCheck` bridge

## Blockers

None.

## Next up

1. Phase 1: Workflow + revision upload/import APIs
2. Phase 1: Workspace + tip upload
3. Phase 1: Sync `POST /runs` (mock) + approve/resume + cold inspect

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
