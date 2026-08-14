# Tasks

Active work only. Archive completed sections to `log/archive/` periodically.

## Now

- [ ] Discard / GC stranded warm sandboxes (terminal or dead job still
  holding `sandbox_path`; operator discard API or sweeper)
- [ ] Phase 3: Users / API keys, caps, GC

## Next

- [ ] Phase 4: In-product revision editing; lab experiment routes
- [ ] Optional: S3 BlobStore; WebSocket; promote subject → Workflow
- [ ] Optional: normalize uploaded tars (strip single wrapper dir, drop
  `._*` / `__MACOSX` / `.hwfl`)
- [ ] Optional: lone-module revision import (pack single `.md` as project)

## Done

- [x] `GET /runs/:id/workspace` live warm sandbox download (2026-08-14)
      — read-only pack omit `.hwfl/`; does not promote tips; 409
      `sandbox_not_warm` when cold; fixture `run-write-ask`; see
      [log/2026-08.md](log/2026-08.md)
- [x] HTTP extend for `awaiting_extend` + hwfl JSON `Either` (2026-08-14)
      — Bridge `inputsFromJson` / `valueToAeson` / `extendDriver`;
      `POST …/extend`; schema CHECK; fixture `run-extend`; see
      [log/2026-08.md](log/2026-08.md)
- [x] HTTP choose / reply for `awaiting_choice` / `awaiting_input`
      (2026-07-19) — Bridge `chooseDriver` / `replyDriver`; Runs
      `chooseRun` / `replyRun`; `POST …/choose` + `…/reply`; pause
      fields + `choice_options`; fixtures `run-choose` / `run-chat`;
      see [log/2026-07.md](log/2026-07.md)
- [x] `HWFL_SERVER_LLM_DUMP` + hwfl pause status plumbing (2026-07-19) —
  see [log/2026-07.md](log/2026-07.md)
- [x] Separate test Postgres DB (2026-07-19) —
  `hwfl_server_test` + `HwflServer.TestDb`; details in
  [log/archive/tasks-2026-07.md](log/archive/tasks-2026-07.md)
- [x] Revision file browse (2026-07-19) — `GET …/revisions/:id/files` +
  `…/files/*path`; details in
  [log/archive/tasks-2026-07.md](log/archive/tasks-2026-07.md)
- [x] Archive workspace tip before sandbox tear-down (2026-07-18) —
  `finalizeOutcome` / `finalizeDriverError`; tip excludes `.hwfl/`;
  `result_workspace_tip_id` + `current_tip_id`; keep sandbox on pack fail
- [x] Global model catalog + revision override (2026-07-18) —
  `HWFL_SERVER_MODEL_CATALOG`; local `model-catalog.json` wins
- [x] UI gaps: list workspaces, step, tip browse (2026-07-18) —
  details in [log/archive/tasks-2026-07.md](log/archive/tasks-2026-07.md)
- Earlier Phase 0–2 work archived there as well.
