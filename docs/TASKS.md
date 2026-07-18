# Tasks

Active work only. Archive completed sections to `log/archive/` periodically.

## Now

- [ ] `GET /workspaces` — list workspaces (unblocks workspace list UI)
- [ ] `POST /runs/:id/step` — wire `driverStep` (unblocks Step on paused runs)
- [ ] Tip browse APIs — list (and optionally read) files inside a tip

## Next

- [ ] Phase 3: Users / API keys, caps, GC
- [ ] Phase 4: In-product revision editing; lab experiment routes
- [ ] Optional: S3 BlobStore; WebSocket; promote subject → Workflow

## Done

- [x] Phase 2: Observer → SSE + job queue + idle sandbox TTL (2026-07-18)
- [x] Phase 1: Cold inspect (meta, spans, redacted snapshot/show) (2026-07-18)
- [x] Phase 1: Sync `POST /runs` (mock) + approve/resume (2026-07-18)
- [x] Phase 1: Workspace + tip upload (2026-07-18)
- [x] Phase 1: Workflow + revision upload/import APIs (2026-07-18)
- Phase 0 archived in [log/archive/tasks-2026-07.md](log/archive/tasks-2026-07.md).
