# Spec 04 — HTTP API and SSE

Base path: `/api/v1`. JSON unless streaming. All routes authenticated
except health (see [05-auth.md](05-auth.md)).

Ids in paths are control-plane UUIDs unless noted. Responses include
`hwfl_run_id` when known.

This is the **target** surface; Phase 0–1 may ship a subset. Mark phase
in handlers as they land.

---

## 1. Health

| Method | Path | Auth | Notes |
| ------ | ---- | ---- | ----- |
| GET | `/health` | no | Liveness |
| GET | `/ready` | no | DB + data root writable |

---

## 2. Workflows and revisions

| Method | Path | Body / notes | Phase |
| ------ | ---- | ------------ | ----- |
| POST | `/workflows` | `{ name }` | 1 |
| GET | `/workflows` | list | 1 |
| GET | `/workflows/:workflow_id` | metadata + latest revision summary | 1 |
| DELETE | `/workflows/:workflow_id` | soft-delete | 1 |
| POST | `/workflows/:workflow_id/revisions` | multipart archive or `{ source, fixture_key, … }` | 1 |
| GET | `/workflows/:workflow_id/revisions` | list | 1 |
| GET | `/workflows/:workflow_id/revisions/:revision_id` | metadata + check cache | 1 |
| POST | `/workflows/:workflow_id/revisions/:revision_id/check` | → `driverCheck` | 0–1 |
| GET | `/workflows/:workflow_id/revisions/:revision_id/files` | list paths in revision archive | 1 |
| GET | `/workflows/:workflow_id/revisions/:revision_id/files/*path` | read file contents (path traversal rejected) | 1 |

In-product module tree **edit** APIs are Phase 4; until then, new content
arrives only as new revisions (upload/fixture). Revision file browse is
control-plane read of stored archives (same model as workspace tip browse),
not live sandbox FS. List responses include optional `entry_path` for UI
context.

### Check response (suggested)

```json
{
  "ok": true,
  "kind": "project",
  "summary": { "modules": 3, "skills": 1 }
}
```

Failure: `{ "ok": false, "error": { "code": "check_failed", "message": "…", "diagnostics": [] } }`.

---

## 3. Workspaces

| Method | Path | Notes | Phase |
| ------ | ---- | ----- | ----- |
| POST | `/workspaces` | `{ name? }` empty tip | 1 |
| GET | `/workspaces` | list | 1 |
| GET | `/workspaces/:workspace_id` | metadata + current tip | 1 |
| POST | `/workspaces/:workspace_id/tips` | upload archive → new tip | 1 |
| GET | `/workspaces/:workspace_id/tips/:tip_id` | metadata | 1 |
| GET | `/workspaces/:workspace_id/tips/:tip_id/files` | list / browse paths in tip | 1 |
| GET | `/workspaces/:workspace_id/tips/:tip_id/files/*path` | read file contents (optional) | 1 |
| GET | `/workspaces/:workspace_id/download` | current tip archive | 1–2 |
| DELETE | `/workspaces/:workspace_id` | soft-delete | 1 |

Workflow `fs.*` still runs only inside the sandbox during execution;
tip browse is control-plane read of stored archives, not live sandbox FS.
To fetch files written during a warm pause, use
`GET /runs/:run_id/workspace` (does not promote a tip).

---

## 4. Runs

| Method | Path | Maps to | Phase |
| ------ | ---- | ------- | ----- |
| POST | `/runs` | enqueue or sync `driverRun` | 1 |
| GET | `/runs` | Postgres index | 1 |
| GET | `/runs/:run_id` | row + summaries | 1 |
| POST | `/runs/:run_id/step` | `driverStep` | 1 |
| POST | `/runs/:run_id/resume` | `driverResume` | 1 |
| POST | `/runs/:run_id/approve` | `driverApprove` (+ continue) | 1 |
| POST | `/runs/:run_id/choose` | `driverChoose` (+ continue); body `{ "selected" }` | 1 |
| POST | `/runs/:run_id/reply` | `driverReply` (+ continue); body `{ "text" }` | 1 |
| POST | `/runs/:run_id/extend` | `driverExtendAgent` (+ continue); body `{ "extra_rounds" }` | 1 |
| GET | `/runs/:run_id/show` | `driverShow` or stored text | 1 |
| GET | `/runs/:run_id/spans` | stored / warm `driverReadSpans` | 1 |
| GET | `/runs/:run_id/snapshot` | **redacted** only | 1 |
| GET | `/runs/:run_id/meta` | meta | 1 |
| GET | `/runs/:run_id/workspace` | live warm sandbox tar (omit `.hwfl/`); 409 if cold | 1 |
| GET | `/runs/:run_id/events` | **SSE** live | 2 |

### `POST /runs` request

```json
{
  "workflow_id": "…",
  "workflow_revision_id": "…",
  "workspace_id": "…",
  "workspace_tip_id": null,
  "inputs": { "path": "README.md", "n": 3 },
  "mode": "run",
  "provider": "mock",
  "skip_check": false,
  "cost": false,
  "async": true,
  "client_request_id": null
}
```

- Omit `workflow_revision_id` → use latest revision for the workflow
  (document; or require explicit id in v1 for reproducibility).
- `async: true` (Phase 2 default for non-mock): `202` + `{ run_id, job_id, status }`.
- `async: false` (Phase 1 OK): block until first pause/complete/fail.

### Pause / human gates

See [03-runtime.md](03-runtime.md) §3.1–3.4. On pause statuses the API
returns `202` with `code` matching run status and a gate envelope:

| Status | Body fields (suggested) |
| ------ | ----------------------- |
| `awaiting_confirm` | `confirm: { title, detail }` |
| `awaiting_choice` | `choice: { title, detail, options }` |
| `awaiting_input` | `ask: { prompt, detail }` |
| `awaiting_extend` | `extend: { rounds_used, rounds_budget, suggested_extra }` |

`GET /runs/:id` should expose the same gate fields once persisted.

---

## 5. SSE — `GET /runs/:run_id/events`

Event envelope:

```json
{
  "type": "span_open" | "span_close" | "progress" | "paused" | "finished" | "heartbeat",
  "at": "2026-07-18T12:00:00Z",
  "run_id": "<uuid>",
  "hwfl_run_id": "run-…",
  "payload": { }
}
```

Map `ObsEvent` → `type` / `payload` 1:1 (attrs already redacted by hwfl
where applicable). Heartbeat every N seconds.

**Subscription rules:**

- Auth required; tenant must own the run.
- Late subscribers: fetch cold meta/spans via REST, then live events —
  do not replay full history on the SSE stream.
- Fan-out: one Observer per worker invocation; N SSE clients via bus.

---

## 6. Error model

| Situation | Status |
| --------- | ------ |
| Validation | 400 |
| Auth | 401 |
| Wrong tenant / forbidden | 403 |
| Unknown id | 404 |
| Check failed | 422 (or 400 + `check_failed`) |
| Conflict (e.g. approve when not awaiting; `sandbox_not_warm`) | 409 |
| Queued / paused awaiting client | 202 |
| Success | 200 |
| Provider/runtime failure | 502 / 500 + `run_failed` |
| Sync timeout | 504 |

```json
{
  "ok": false,
  "error": {
    "code": "awaiting_confirm",
    "message": "awaiting confirm: Deploy?",
    "run_id": "…",
    "confirm": { "title": "Deploy?", "detail": "…" }
  }
}
```

Choice / ask / extend pauses use the same envelope shape with `choice`,
`ask`, or `extend` instead of `confirm` (see pause table above).

---

## 7. Out of scope for early phases

- Experiment / trial routes (Phase 4)
- WebSocket alternative to SSE
- OIDC login UI
- Nested child runs as first-class list entities
