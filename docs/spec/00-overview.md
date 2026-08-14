# Spec 00 — Overview and plan

Normative overview for hwfl-server. Requirements origin: [idea.md](../idea.md).
Architecture: [architecture.md](../architecture.md). Sibling specs bind detail.

When this doc and hwfl library behaviour disagree on the **machine**, trust
hwfl code/tests. When this doc and idea.md disagree on **product**, update
this doc (or idea) deliberately and log the decision.

---

## 1. Purpose

Remote control plane: authenticate, store workflow revisions and workspace
trees, run hwfl via `Hwfl.Driver`, stream live Observer events, and keep
durable history in Postgres + BlobStore. Not a remote shell; not a second
interpreter.

---

## 2. Locked planning decisions

| Topic | Decision |
| ----- | -------- |
| Sandbox | **Warm** while paused / awaiting_confirm / awaiting_choice / awaiting_input / awaiting_extend; tear down on terminal finish or idle TTL; rehydrate from DB/blobs when cold |
| Nested `meta.invoke` | **Parent artifacts only** in v1 (not top-level Runs) |
| Auth (MVP) | Shared **bearer token** + single **default tenant** |
| Promote subject → Workflow | **Post-v1** |
| Blobs | **Local FS BlobStore** behind an interface (`DATA_ROOT/blobs/`); Postgres holds metadata + content hashes |
| Live transport | **SSE first**; WebSocket later if needed |
| Workflow editing | **Upload / import revision + read APIs** first; in-product tree editor later |
| Schema evolution (early) | **No versioned migrations** — one `sql/schema.sql`; wipe DB volume and re-apply on change |

---

## 3. Document map

| Spec | Contents |
| ---- | -------- |
| [01-domain.md](01-domain.md) | Entities, statuses, instrument vs subject |
| [02-persistence.md](02-persistence.md) | Postgres schema, BlobStore, checkpoint rules |
| [03-runtime.md](03-runtime.md) | Sandbox lifecycle, Driver bridge, Observer |
| [04-api.md](04-api.md) | HTTP + SSE surface |
| [05-auth.md](05-auth.md) | Phase A auth and tenant isolation |

---

## 4. Implementation phases

### Phase 0 — Skeleton

- Cabal package depending on local `../hwfl`
- Config (`DATA_ROOT`, DB URL, bind, auth token)
- Health / ready endpoints
- Postgres: apply `sql/schema.sql` (tenants, workflows, revisions,
  workspaces, tips, runs, approve_events; seed default tenant). Wipe volume
  and re-apply when the schema changes — no migration runner yet.
- BlobStore local backend
- Bridge: materialize a fixture revision → `driverCheck`

**Exit:** `POST …/check` (or internal) succeeds against a vendored/copied
hwfl example.

### Phase 1 — Sync run loop (MVP)

- Import workflow revision (archive upload) + create workspace tip
- `POST /runs` with `async: false`, mock provider
- Warm sandbox; persist run row; checkpoint on pause/finish
- Approve + resume for `human.confirm` example
- Cold read: meta, spans, redacted snapshot / show from stored artifacts
  (or warm FS while sandbox alive)

**Exit:** CLI tutorial parity over HTTP (check → run → approve → resume →
show) with DB as system of record after the run.

### Phase 2 — Live events + async

- Observer → SSE (`GET /runs/:id/events`)
- Job queue (`SKIP LOCKED`); `async: true` default for non-mock
- Real `LlmProvider` from server secrets
- Idle sandbox TTL + rehydrate path exercised in tests

**Exit:** Client sees span_open/close and pause over SSE without polling FS.

### Phase 3 — Multi-user hardening

- Users / API keys (or OIDC); per-user ownership
- Rate limits, concurrent caps, GC for blobs and soft-deletes
- Workspace upload/download browse APIs polished
- Optional OpenAPI

### Phase 4 — Lab / product depth

- In-product workflow revision editing
- Experiment / trial indexing (orchestrate hwfl compare-style modules)
- Optional promote subject → Workflow revision
- Optional WebSocket; optional S3 BlobStore

---

## 5. Acceptance criteria (MVP = end of Phase 1–2)

### Must

1. No interpreter reimplementation — only `Hwfl.Driver` (+ provider/observer).
2. Workflow revision and workspace tip are distinct; runs pin both.
3. Durable product state in Postgres + BlobStore; sandbox FS is ephemeral.
4. Check fails closed before run when `skip_check` is false.
5. Confirm gate: pause → approve yes/no → continue/deny.
6. Checkpoint during run (not only after completion); crash recovery from
   blobs + last snapshot, not from a deleted temp dir.
7. Live path uses Observer → SSE; cold path uses stored artifacts / driver
   helpers on warm sandbox.
8. Snapshot HTTP responses are redacted; no provider keys in API bodies.
9. Mock provider path works offline in CI.

### Must not

10. Scrape `spans.jsonl` for live UX.
11. Put HTTP/auth/queue into the hwfl repository.
12. Expose raw sandbox paths or arbitrary absolute paths from clients.
13. Auto-promote workspace subjects to Workflow entities.

---

## 6. Testing strategy

| Layer | What |
| ----- | ---- |
| Unit | JSON ↔ `Value`; status mapping; auth extractors; BlobStore hash |
| Bridge | Temp sandbox + `driverCheck` / `driverRun` mock on hwfl examples |
| API | WAI / Servant tests; approve flow; SSE pause event |
| Integration | Ephemeral Postgres; warm → tear-down → rehydrate resume |
| CI | Mock provider only |

Reuse hwfl `examples/` as fixtures (path dependency / copied trees).

---

## 7. Configuration (illustrative)

| Key | Purpose |
| --- | ------- |
| `HWFL_SERVER_DATA_ROOT` | Absolute root for blobs + sandbox temp |
| `HWFL_SERVER_DATABASE_URL` | Postgres (server / product data) |
| `HWFL_SERVER_TEST_DATABASE_URL` | Integration tests (default `…/hwfl_server_test`) |
| `HWFL_SERVER_BIND` | e.g. `0.0.0.0:8080` |
| `HWFL_SERVER_AUTH_TOKEN` | Phase A bearer |
| `HWFL_SERVER_LLM_PROVIDER` | `mock` \| `simple` \| … |
| `HWFL_SERVER_MODEL_CATALOG` | Global llm-simple catalog path; revision-local `model-catalog.json` overrides |
| `HWFL_SERVER_LLM_DUMP` | Opt-in llm-simple JSON dumps under `./dumps` (default false) |
| Provider secrets | Host env / secret store only |
| `HWFL_SERVER_MAX_CONCURRENT_RUNS` | Worker cap |
| `HWFL_SERVER_SANDBOX_IDLE_TTL_SEC` | Warm sandbox idle tear-down |

---

## 8. Suggested package layout

```text
hwfl-server/
  cabal.project          # path: ../hwfl
  hwfl-server.cabal
  app/Main.hs
  src/HwflServer/
    App.hs Api.hs Auth.hs Config.hs
    Db.hs Jobs.hs Sandbox.hs BlobStore.hs
    Hwfl/Bridge.hs Hwfl/ObserverBus.hs
    Llm.hs
  sql/schema.sql         # full schema; wipe DB + re-apply in early dev
  test/
  docs/
```
