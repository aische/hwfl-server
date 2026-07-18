# Status

Last updated: 2026-07-18

## Current focus

Planning complete: architecture + normative specs written from `idea.md`.
Next: Phase 0 skeleton (Cabal + hwfl path dep + health + `sql/schema.sql` +
BlobStore + `driverCheck` bridge).

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Locked planning decisions (warm sandbox, SSE, FS BlobStore, Phase A auth, …)
- Wrote [architecture.md](architecture.md) and [spec/](spec/) 00–05
- Early DB: wipe volume + re-apply `sql/schema.sql` (no migration runner)

## Blockers

None.

## Next up

1. Phase 0: Cabal package with `../hwfl`, config, health/ready
2. Postgres `sql/schema.sql` (wipe/re-apply) + local BlobStore
3. Bridge: fixture revision → `driverCheck`

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
