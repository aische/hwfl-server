# Tasks

Active work only. Archive completed sections to `log/archive/` periodically.

## Now

- [ ] HTTP choose / reply for `awaiting_choice` / `awaiting_input`
  - [ ] Bridge: `chooseDriver` / `replyDriver` → `driverChoose` / `driverReply`
  - [ ] Runs: `ChooseRequest { selected }`, `ReplyRequest { text }`;
        `chooseRun` / `replyRun` (status-gate + `continueExisting`,
        same pattern as `approveRun`)
  - [ ] API: `POST /runs/:id/choose`, `POST /runs/:id/reply` → `respondRun`
  - [ ] Pause fields: extend `outcomeConfirm` (or sibling) for choice
        title/detail + ask prompt/detail; persist `choice_options` on run
        (column or jsonb); widen 202 pause envelope (`choice` / `ask`)
  - [ ] Resume/step conflict messages → point at choose/reply
  - [ ] Fixtures + tests: `run-choose` / `run-chat` project wrappers;
        pause → choose/reply → complete; wrong status 409; invalid
        selection (hwfl validates option membership)
  - [ ] Spec: [03-runtime.md](spec/03-runtime.md) §3.2–3.3,
        [04-api.md](spec/04-api.md) routes + pause envelope
  - Audit optional: new `human_events` or skip (spans already record
    `HostHumanChoice` / `HostHumanAsk`); do **not** overload `approve`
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
