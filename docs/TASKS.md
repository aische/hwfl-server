# Tasks

Active work only. Archive completed sections to `log/archive/` periodically.

## Now

- [ ] Phase 0: Cabal project + path dependency on `../hwfl`
- [ ] Phase 0: Config, `DATA_ROOT`, health/ready endpoints
- [ ] Phase 0: `sql/schema.sql` + seed default tenant (wipe DB to evolve)
- [ ] Phase 0: Local BlobStore backend
- [ ] Phase 0: Sandbox materialize fixture → `driverCheck` over HTTP

## Next

- [ ] Phase 1: Workflow + revision upload/import APIs
- [ ] Phase 1: Workspace + tip upload
- [ ] Phase 1: Sync `POST /runs` (mock provider) + approve/resume
- [ ] Phase 1: Cold inspect (meta, spans, redacted snapshot/show)
- [ ] Phase 2: Observer → SSE + job queue + idle sandbox TTL

## Later

- [ ] Phase 3: Users / API keys, caps, GC
- [ ] Phase 4: In-product revision editing; lab experiment routes
- [ ] Optional: S3 BlobStore; WebSocket; promote subject → Workflow

## Done

See [log/archive/](log/archive/) for completed batches.
