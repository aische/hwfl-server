# Tasks

Active work only. Archive completed sections to `log/archive/` periodically.

## Now

- [ ] **Archive workspace tip before sandbox tear-down** — On terminal
  outcomes (`completed` / `failed` / `cancelled`) and in
  `finalizeDriverError`:
  1. Checkpoint run artifacts (existing).
  2. Pack `warm.wsWorkspaceDir` → tip blob + `workspace_tips` row
     (parent = tip the run started from, if any). Prefer excluding
     `.hwfl/` from the tip archive.
  3. Set `runs.workspace_tip_id` and `workspaces.current_tip_id`.
  4. **Only then** `tearDownSandbox` and clear `sandbox_path`.
  If pack/DB fails: leave sandbox on disk with `sandbox_path` set; do
  not delete. Process crash mid-run likewise leaves the sandbox (no tip
  yet). Hook: `finalizeOutcome` / `finalizeDriverError`. Verify via tip
  browse + `GET /workspaces/:id/download` after a coding-agent-style run.
  Manual discard / GC of stalled sandboxes is a follow-up (Next).

## Next

- [ ] Discard / GC stranded warm sandboxes (terminal or dead job still
  holding `sandbox_path`; operator discard API or sweeper)
- [ ] Phase 3: Users / API keys, caps, GC
- [ ] Phase 4: In-product revision editing; lab experiment routes
- [ ] Optional: S3 BlobStore; WebSocket; promote subject → Workflow
- [ ] Optional: normalize uploaded tars (strip single wrapper dir, drop
  `._*` / `__MACOSX` / `.hwfl`)

## Done

- [x] Global model catalog + revision override (2026-07-18) —
  `HWFL_SERVER_MODEL_CATALOG`; local `model-catalog.json` wins
- [x] UI gaps: list workspaces, step, tip browse (2026-07-18) —
  details in [log/archive/tasks-2026-07.md](log/archive/tasks-2026-07.md)
- Earlier Phase 0–2 work archived there as well.
