# Status

Last updated: 2026-07-18

## Current focus

UI-blocking API gaps done. Next: Phase 3 (users / API keys, caps, GC).

## North star

Remote control plane for hwfl: DB/blobs as system of record, ephemeral
sandboxes for execution, HTTP + SSE over `Hwfl.Driver`. See [idea.md](idea.md).

## Done recently

- Global `HWFL_SERVER_MODEL_CATALOG` with revision-local `model-catalog.json`
  override for `simple` provider + `drrModelCatalog`
- `GET /workspaces` list; tip browse (`…/tips/:id/files` + file read);
  `POST /runs/:id/step` via `driverStep`
- Phase 2: ObserverBus + SSE; async `POST /runs`; idle sandbox TTL
- Phase 1: Cold inspect; sync runs + approve/resume; workspace tips;
  workflow CRUD + revision check

## Blockers

None.

## Next up

1. Phase 3: Users / API keys, caps, GC
2. Phase 4: In-product revision editing; lab experiment routes
3. Optional: S3 BlobStore; WebSocket; promote subject → Workflow

## Deferred

- In-product workflow editor (Phase 4)
- Promote subject → Workflow (post-v1)
- WebSocket, S3 BlobStore, multi-user auth (Phase 3+)
- Lab experiment APIs (Phase 4)
- Async resume/approve/step job kinds (HTTP sync for now; table supports them)
- Upload archive normalize (strip wrapper dir / macOS junk)
