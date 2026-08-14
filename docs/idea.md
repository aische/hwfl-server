# hwfl-server — idea / requirements

High-level requirements for the remote control plane that depends on the
**hwfl** Haskell library. Not a full API/schema spec — see
[architecture.md](architecture.md) and [spec/](spec/) for the normative
plan.

**Depends on:** hwfl as a library (`Hwfl.Driver` + `Observer` + run-store).
Pin a git commit / version; treat `Hwfl.Driver` as the contract.

---

## Problem

hwfl already runs durable workflows locally (CLI + library). Operators and
multi-user products need a **remote control plane**: authenticate users,
store and edit workflow programs, trigger / step / approve runs, watch live
progress, and keep durable history — without turning the server into a
reimplemented interpreter or a remote shell.

---

## Goals

1. **Multi-user product** — users (and later tenants/orgs) own workflows,
   workspaces, and runs; isolation is mandatory.
2. **Call hwfl, don’t reimplement it** — check / run / step / resume /
   approve / show and live events go through `Hwfl.Driver` and `Observer`.
3. **Durable system of record outside the ephemeral sandbox** — everything
   the product must remember lives in the database (and blob/object
   storage). The filesystem is for **executing** a run, not for long-term
   storage.
4. **Edit workflows in the product** — create / revise markdown module
   trees; runs pin an immutable revision so history stays reproducible.
5. **Separate workspace data** — upload / download / browse workspace
   trees independently of workflow source.
6. **Full run lifecycle over the network** — start, step, resume, approve
   human/exec confirms; stream live span / pause / finish events; inspect
   results, spans, and redacted snapshots afterward.
7. **Support lab-style meta workflows** — semantic-check, compare /
   evolution, coding-agent: a parent workflow may treat another
   project-shaped tree as **data inside its workspace** without every such
   tree becoming a first-class Workflow entity.

---

## Core concepts (requirements)

Keep these distinct in the product model and UI:

| Concept | Meaning |
| ------- | ------- |
| **Workflow (project)** | Owned, editable program: modules, `project.json`, skills. Versioned. |
| **Workflow revision** | Immutable snapshot of a workflow tree. Every run pins one. |
| **Workspace** | Sandbox file tree the run’s `fs.*` / `exec.*` see. Versioned tips / archives. |
| **Run** | One execution of a workflow revision against a workspace tip (or empty). |

**Instrument vs subject:** the workflow you *run* is the instrument. A
project-shaped directory *inside* that run’s workspace (genome candidate,
semantic-check target, coding-agent target) is a **subject** — opaque
files unless the user explicitly promotes or links it to a Workflow.

---

## Persistence requirements

### Database (and blob store) — system of record

Persist at least:

- Users / sessions (and tenant/org when multi-tenant)
- Workflows and **immutable revisions** (source trees as blobs/archives)
- Workspaces and **tips / archives** (file trees as blobs/archives)
- Runs: status, linkage to workflow revision + workspace tip, inputs,
  timestamps, cost/error summaries, approve audit
- Run artifacts: snapshots, span/event streams (as blobs or append-only
  storage keyed from the run row)
- Encrypted LLM / provider secrets (never in workflow source)
- Job / worker ownership for async execution (when runs are queued)

Large artifacts (project tarballs, workspace zips, snapshots, span logs)
may live in object storage with pointers in Postgres; metadata and
queries stay relational.

### Filesystem — execution only

On run (and on step / resume / approve if the sandbox was torn down):

1. Materialize the pinned workflow revision and workspace tip into temp
   directories.
2. Execute via hwfl (`driverRun` / `driverStep` / `driverResume` /
   `driverApprove`) with an `Observer`.
3. Persist durable checkpoints **during** the run (spans as they happen;
   snapshot + status on pause / confirm / finish) — not only after
   completion.
4. On finish (or idle pause policy): archive final workspace tip if
   needed, then delete the temp sandbox.

Crash recovery must rehydrate from persisted revision + workspace tip +
last snapshot, not from a half-deleted temp directory.

---

## Product / frontend requirements

Users must be able to:

- Create and edit workflows (module tree); save new revisions
- Create workspaces; upload / download a workspace folder (or archive)
- Check a workflow (static) before or without running
- Start a run (optionally in step mode); step / resume / approve
- Watch live events (spans, progress, pause with confirm title/detail,
  finished)
- Inspect run history: status, results, spans, redacted snapshot/show
- Download the live sandbox workspace while a run is warm / paused
- See which workflow revision and workspace tip a run used

Auth-gated; no cross-user access to workflows, workspaces, or runs.

---

## Runtime / integration requirements

- **Live path:** map `Observer` events to WebSocket or SSE. Do not scrape
  `spans.jsonl` for live UX.
- **Cold path:** list/read run meta, spans, show, redacted snapshot via
  driver helpers or stored artifacts.
- **Redaction:** never expose raw secrets over HTTP (spans/show already
  redact in hwfl; snapshot APIs must redact — `driverReadSnapshot` alone
  is not safe to ship cleartext).
- **LLM providers:** constructed by the server from tenant secrets;
  workflows do not embed API keys.
- **Concurrency:** scale with many sandboxes / workers; one active machine
  per run. Nested `meta.invoke` runs are children of the parent run’s
  workspace unless explicitly promoted.

---

## Non-goals (this product / v1)

- Reimplementing the hwfl ML kernel, host ops, or interpreter
- Putting HTTP/auth/queue code back into the hwfl repository
- Treating the server as a remote terminal / arbitrary shell
- Requiring a DB-backed hwfl `RunStoreBackend` before first ship (FS
  backend inside the temp sandbox is enough)
- Auto-promoting every project-shaped subdirectory into a Workflow entity
- IDE / inline-diff product shell
- Perfect chat UX on day one — machine API + run UX first

---

## Constraints

- Haskell control plane depending on the hwfl **library** (not long-term
  “shell out to CLI”)
- Postgres (or equivalent) for relational metadata; blob/object store for
  large trees and run artifacts
- Project ≠ workspace unless a task deliberately edits the project in place
- Prefer keeping genetic / compare / mutate **logic** in hwfl modules;
  the server orchestrates materialization, auth, and APIs

---

## Open questions (resolved 2026-07-18)

See [spec/00-overview.md](spec/00-overview.md) §2 and [log/2026-07.md](log/2026-07.md).

| Topic | Decision |
| ----- | -------- |
| Warm sandbox vs always rehydrate | Warm while paused / human gates; tear down on finish or idle TTL |
| Nested `meta.invoke` in run list | Parent artifacts only in v1 |
| First auth model | Shared bearer + default tenant (Phase A) |
| Promote subject → Workflow | Post-v1 |
| Blob storage MVP | Local FS BlobStore behind an interface (not PG large objects) |
| Live transport | SSE first |
| Workflow editing MVP | Upload/import revision + read; editor later |
| Schema evolution (early) | One `sql/schema.sql`; wipe DB volume and re-apply (no migrations yet) |

---

## Relationship to hwfl

| Concern | Where |
| ------- | ----- |
| Language, check, durable machine, spans, host ops | **hwfl** |
| Auth, users, HTTP/WS, queue, product persistence, UX | **hwfl-server** |
| Lab genomes / subjects as files | Workspace content (optional link to a Workflow revision) |

When behaviour of the machine is unclear, hwfl code and tests win; this
repo only schedules and persists around that machine.
