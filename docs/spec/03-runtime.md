# Spec 03 — Runtime and hwfl bridge

How the control plane executes runs via **Hwfl.Driver** without owning
interpreter semantics. Authoritative Driver surface: hwfl
`src/Hwfl/Driver.hs` (pin local `../hwfl`).

---

## 1. Driver operations (mapping)

| Control-plane action | Driver |
| -------------------- | ------ |
| Check revision | `driverCheck` on materialized project path |
| Start run | `driverRun` with `DriverRunRequest` |
| One transition | `driverStep` |
| Continue until pause/complete/fail | `driverResume` |
| Confirm gate | `driverApprove` then continue (see §3.1) |
| Choice gate | `driverChoose` then continue (see §3.2) |
| Ask / chat gate | `driverReply` then continue (see §3.3) |
| Agent round-budget gate | `driverExtendAgent` then continue (see §3.4) |
| Text inspect | `driverShow` |
| Cold/warm inspect | `driverReadMeta` / `driverReadSpans` / `driverReadSnapshot` |

Do **not** fork interpreter modules into this repo. If the façade is
awkward, fix hwfl and bump the path dependency.

### 1.1 `DriverRunRequest` (fields that matter)

| Field | Control-plane source |
| ----- | -------------------- |
| `drrTarget` | Unpacked workflow revision directory |
| `drrWorkspace` | Warm sandbox workspace root |
| `drrInputs` | JSON → `Value` (see domain spec) |
| `drrProvider` | Server-constructed `LlmProvider` |
| `drrSkipCheck` | Request flag (default false) |
| `drrModelCatalog` | Resolved catalog path: revision-local `model-catalog.json` if present, else `HWFL_SERVER_MODEL_CATALOG` |
| `drrMode` | `StepRun` (`run`) or `StepOnce` (`step`) |
| `drrObserver` | ObserverBus → SSE + checkpoint hooks |
| `drrCost` | Request flag |
| `drrRunId` | Optional; else library assigns → store as `hwfl_run_id` |

### 1.2 Outcomes

| `RunOutcome` | Implication |
| ------------ | ----------- |
| `OutcomeCompleted` | Terminal success; checkpoint; tear down |
| `OutcomePaused` | Persist pause/confirm; keep warm; notify SSE |
| `OutcomeFailed` | Terminal failure; checkpoint; tear down |

---

## 2. Sandbox manager

### 2.1 Ensure warm

Before `driverRun` / `driverStep` / `driverResume` / `driverApprove` /
`driverChoose` / `driverReply` / `driverExtendAgent`:

1. If `runs.sandbox_path` exists and directory is valid → reuse.
2. Else **rehydrate**:
   - Create `{DATA_ROOT}/sandboxes/{tenant}/{run_id}/project` from revision blob
   - Create `…/workspace` from pinned tip blob (or empty)
   - Restore run-store files under `workspace/.hwfl/runs/{hwfl_run_id}/`
     from last snapshot/spans blobs as required for resume
   - Set `sandbox_path`

Exact restore format must match hwfl FS run-store layout
(`.hwfl/runs/<id>/meta.json`, `snapshot.json`, `spans.jsonl`, …). Prefer
writing files hwfl already understands rather than inventing a parallel
format.

### 2.2 Warm policy

| Status | Sandbox |
| ------ | ------- |
| `running`, `starting` | Warm |
| `paused`, `awaiting_confirm`, `awaiting_choice`, `awaiting_input`, `awaiting_extend` | Warm until idle TTL |
| `completed`, `failed`, `cancelled` | Tear down after final archive |
| Idle past `SANDBOX_IDLE_TTL_SEC` | Checkpoint if needed, tear down, clear `sandbox_path` |

### 2.3 Tear-down

Order is mandatory for intentional terminal finishes:

1. Ensure latest snapshot/spans blobs are durable.
2. Pack workspace tree → new `workspace_tips` row / blob; set
   `runs.result_workspace_tip_id` and `workspaces.current_tip_id`
   (parent = tip the run started from / `runs.workspace_tip_id`, if
   any). Prefer omitting `.hwfl/` from the tip archive. Do not overwrite
   the start pin `workspace_tip_id`.
3. **Only after** tip persistence succeeds: delete sandbox directory and
   set `sandbox_path = NULL`.

If packing or tip insert fails, leave the sandbox and `sandbox_path`
intact so the tree can be recovered or discarded later. Process crash
before tip pack likewise leaves the warm root on disk. Operator discard
/ GC of stranded sandboxes is separate from tip lifecycle (tips stay
until explicit tip GC).

### 2.4 Live workspace download

`GET /runs/:run_id/workspace` packs the warm sandbox workspace with the
same omit-`.hwfl/` filter as terminal tip archive. It is **read-only**:
no BlobStore write, no `workspace_tip_id` / `current_tip_id` change.
If `sandbox_path` is missing or the directory is gone (terminal tear-down
or idle TTL), return `409 sandbox_not_warm` and point the client at
`GET /workspaces/:id/download`.

### 2.5 Concurrency

- One active driver invocation per run.
- No second active job for the same `run_id` (DB unique partial index).
- Parallelism across different runs/workspaces is fine.
- Do not assume hwfl `par` overlaps host IO across branches.

---

## 3. Observer and live events

```text
type Observer = ObsEvent -> IO ()
```

Events: `ObsSpanOpen`, `ObsSpanClose`, `ObsProgress`, `ObsPaused`,
`ObsFinished`.

Compose:

1. **Checkpoint observer** — update Postgres + BlobStore (see persistence).
2. **Bus observer** — broadcast to SSE subscribers for that run.
3. Optional logging observer via `mappendObserver`.

**Never** scrape `spans.jsonl` in a tight loop for live UX.

### 3.1 Approve continuation policy

When status is `awaiting_confirm`:

1. Client `POST …/approve` with `{ "yes": true|false }`.
2. Write `approve_events`.
3. Worker calls `driverApprove` with the same Observer wiring.
4. **Recommendation (normative for v1):** on `yes`, approve resolves the
   gate and the worker **continues** with resume/`StepRun` until next
   pause/complete/fail. On `no`, finalize per hwfl deny semantics.

`driverResume` / `driverStep` refuse to proceed while awaiting confirm —
approve is mandatory.

When status is `paused` (step mode) without confirm: client calls `step`
or `resume`, not `approve`.

### 3.2 Choice continuation policy

When status is `awaiting_choice`:

1. Client `POST …/choose` with `{ "selected": "<option>" }` (must be one
   of the pause options; hwfl rejects otherwise).
2. Optionally audit (dedicated human-event row or rely on run spans).
3. Worker calls `driverChoose` with the same Observer wiring; continues
   until next pause/complete/fail.

Do **not** overload `approve`. Resume/step refuse while awaiting choice.

### 3.3 Ask / reply continuation policy

When status is `awaiting_input`:

1. Client `POST …/reply` with `{ "text": "…" }`.
2. Optionally audit; then `driverReply` + continue (chat loops may pause
   again on the next `human.ask`).

Resume/step refuse while awaiting input. Chat UX is a client loop over
reply gates until the workflow completes (e.g. `/quit`).

### 3.4 Agent extend continuation policy

When status is `awaiting_extend` (hwfl `PauseAwaitingAgent` after
`max_rounds` exhaustion):

1. Client `POST …/extend` with `{ "extra_rounds": N }` (`N` must be a
   positive integer).
2. Worker calls `driverExtendAgent` with the same Observer wiring;
   continues until next pause/complete/fail.

Do **not** overload `resume` or `approve`. Resume/step refuse while
awaiting extend.

### 3.5 Pause field persistence

On `OutcomePaused`, persist gate metadata on the run row for cold GET /
HTTP 202 (not only SSE):

| Status | Title/detail columns | Extra |
| ------ | -------------------- | ----- |
| `awaiting_confirm` | confirm title/detail | — |
| `awaiting_choice` | choice title/detail | `choice_options` |
| `awaiting_input` | ask prompt → title, detail | — |
| `awaiting_extend` | exhausted title/detail | `outcome_summary` rounds fields |

---

## 4. LLM providers and secrets

- Construct `LlmProvider` in the server (`mock`, `mock-agent`, `simple`).
  `mock-agent` is a deterministic loop: first round issues a tool call when
  tools are advertised, then stops after a tool result (for `max_rounds` /
  `awaiting_extend` tests).
- API keys only in server env / secret store — never in revision trees or
  request bodies.
- Model catalog for `simple`:
  1. If the materialized revision has `model-catalog.json` at project root,
     use that (workflow override).
  2. Otherwise use the server global path from
     `HWFL_SERVER_MODEL_CATALOG` (default `model-catalog.json`, cwd-relative
     or absolute).
- The same resolved path is passed as `drrModelCatalog` for pricing.
- CI / Phase 1: mock provider, offline.

---

## 5. Security inherited from hwfl

- Workspace path sandboxing and symlink escape failures apply inside the
  warm workspace root.
- `exec.*` only if revision `project.json` enables it.
- HTTP APIs that return snapshots **must** redact; do not ship raw
  cleartext `snapshot.json` from disk. Prefer show / redacted encoding.

---

## 6. Error codes (stable strings)

`check_failed`, `parse_failed`, `run_failed`, `paused`,
`awaiting_confirm`, `awaiting_choice`, `awaiting_input`,
`awaiting_extend`, `stale_project`, `not_found`, `conflict`,
`unauthorized`, `sandbox_violation`, `rehydrate_failed`.
