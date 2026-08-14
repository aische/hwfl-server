# Architecture

Control plane for hwfl workflows. Depends on the **hwfl** library
(`Hwfl.Driver` + `Observer` + FS run-store inside temp sandboxes). Machine
semantics stay in hwfl; this repo schedules, persists, authenticates, and
exposes HTTP/SSE.

Vision: [idea.md](idea.md). Normative detail: [spec/](spec/).

---

## Overview

```text
┌─────────────────────────────────────────────────────────────┐
│  Clients (browser, thin CLI, agents, CI)                    │
└────────────────────────────┬────────────────────────────────┘
                             │ HTTP + SSE
┌────────────────────────────▼────────────────────────────────┐
│  hwfl-server (this repo)                                    │
│  Auth · API · Jobs · BlobStore · Postgres metadata          │
│  Sandbox materialize / warm / tear-down · Observer → SSE    │
└──────────────┬─────────────────────────────┬────────────────┘
               │ Hwfl.Driver + Observer      │ SQL / blobs
┌──────────────▼──────────────┐   ┌──────────▼────────────────┐
│  hwfl library               │   │  Postgres + BlobStore     │
│  check / run / step /       │   │  system of record         │
│  resume / approve / show    │   │  (not the interpreter)    │
│  FS run-store in sandbox    │   └───────────────────────────┘
└─────────────────────────────┘
```

**Rule:** the database (and blob store) is the durable system of record.
The filesystem is for **executing** a run, not for long-term product state.

---

## Components

| Component | Role |
| --------- | ---- |
| **API (Servant)** | Typed HTTP: workflows, revisions, workspaces, runs, check, approve, cold inspect |
| **SSE fan-out** | Maps `Observer` events to per-run SSE streams |
| **Jobs / workers** | Async queue for start / resume / step / approve; does not block Warp |
| **Sandbox manager** | Materialize revision + workspace tip → temp dirs; warm while paused; tear down |
| **Hwfl bridge** | Builds `DriverRunRequest`, converts JSON ↔ `Value`, installs Observer |
| **BlobStore** | Content-addressed archives (workflow revisions, workspace tips, run artifacts) |
| **Postgres** | Relational metadata, run index, approve audit, job rows |
| **Auth** | Phase A: shared bearer → default tenant; later users / API keys |

---

## Persistence split

| Data | Store | Authority |
| ---- | ----- | --------- |
| Users / tenant / API keys | Postgres | control plane |
| Workflow + revision metadata | Postgres | control plane |
| Workflow source trees | BlobStore (immutable archives) | control plane |
| Workspace tip / archive metadata | Postgres | control plane |
| Workspace file trees | BlobStore | control plane |
| Run index, status, inputs, summaries | Postgres | control plane |
| Snapshots, spans, events (product history) | BlobStore + run row pointers | control plane |
| Approve audit | Postgres | control plane |
| Job queue | Postgres (`SKIP LOCKED`) | control plane |
| Active machine snapshot / spans mid-run | FS under warm sandbox `.hwfl/runs/` | **hwfl** (until synced out) |

During a warm run, hwfl’s FS run-store is the live machine truth. Workers
**checkpoint** spans/status/snapshot into BlobStore + Postgres on pause,
confirm, finish, and on a periodic/span cadence so crash recovery never
depends on a half-deleted temp directory.

---

## Sandbox lifecycle

```text
  start / resume / step / approve
           │
           ▼
  ensure warm sandbox (rehydrate from blobs if cold)
           │
           ▼
  driver* + Observer ──► SSE + checkpoint to DB/blobs
           │
     ┌─────┴──────┐
     ▼            ▼
  paused /     completed /
  awaiting     failed
  confirm
     │            │
     ▼            ▼
  keep warm    archive workspace tip if needed;
  (idle TTL)   tear down sandbox
```

- **Warm while** `paused`, `awaiting_confirm`, `awaiting_choice`,
  `awaiting_input`, or `awaiting_extend` (and briefly while `running`).
- **Tear down** on terminal status, or when idle past TTL → next continue
  rehydrates from last checkpoint + pinned revision + workspace tip.
- One active hwfl machine per run; scale by more workers / sandboxes.

---

## Domain boundaries

| Concept | In product model? | Notes |
| ------- | ----------------- | ----- |
| Workflow | Yes | Editable program; revisions are immutable |
| Workflow revision | Yes | Every run pins one |
| Workspace | Yes | Sandbox data; tips / archives in BlobStore |
| Run | Yes | Pins revision + workspace tip |
| Subject (genome / target tree in workspace) | Files only | Opaque until promote (post-v1) |
| Nested `meta.invoke` child | Parent artifact | Not a top-level Run in v1 |

Instrument vs subject: the workflow you *run* is the instrument. A
project-shaped directory *inside* the workspace is subject data, not an
automatic Workflow entity.

---

## Boundaries

**This repo owns:** auth, HTTP/SSE, queue, blob/Postgres persistence,
sandbox scheduling, JSON↔Value conversion, redacted HTTP responses,
product APIs.

**hwfl owns:** language, check, interpreter, host ops, snapshots, spans,
`LlmProvider` interface, FS run-store behaviour inside the sandbox.

**Do not:** reimplement the interpreter; shell out to the CLI long-term;
put Servant/auth into the hwfl package; scrape `spans.jsonl` for live UX;
expose cleartext snapshots or provider keys over HTTP.

---

## Non-goals (in this repo)

- IDE / inline-diff product shell
- Auto-promoting subjects to Workflows
- DB-backed hwfl `RunStoreBackend` as a ship gate
- Perfect chat UX on day one
- Genetic/compare/mutate engines in Haskell (prefer hwfl modules; server orchestrates)

---

## Stack (intended)

- GHC2021, Cabal; `hwfl` via local path (`../hwfl`) until published
- Servant + Warp; SSE for live events
- hasql + hasql-pool; early dev: single `sql/schema.sql` + wipe/re-apply
  (versioned migrations later if needed)
- BlobStore: local filesystem under `DATA_ROOT/blobs/` behind an interface
  (S3-compatible later)
- STM / broadcast for Observer → SSE fan-out
