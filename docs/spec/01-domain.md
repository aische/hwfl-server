# Spec 01 — Domain model

Normative product entities for hwfl-server. See also [idea.md](../idea.md)
and [architecture.md](../architecture.md).

---

## 1. Core entities

| Entity | Meaning |
| ------ | ------- |
| **Tenant** | Isolation boundary. Phase A: single seeded `default` tenant. |
| **User** | Principal (Phase 3+). Phase A may omit rows and stamp actor labels. |
| **Workflow** | Owned, editable program identity (name, ownership). Not a disk path. |
| **Workflow revision** | Immutable snapshot of a workflow tree (archive in BlobStore). |
| **Workspace** | Sandbox data identity. Tips/archives are versioned file trees. |
| **Workspace tip** | Current (or pinned) archive of workspace files used as run input/output. |
| **Run** | One execution of a workflow revision against a workspace tip (or empty tip). |
| **Approve event** | Audit row for human/exec confirm decisions. |
| **Job** | Async unit of work (start / resume / step / approve). |

### 1.1 Instrument vs subject

- **Instrument:** the Workflow revision passed to `driverRun` / check.
- **Subject:** a project-shaped directory *inside* the workspace (genome,
  semantic-check target, coding-agent target). Opaque files in v1.
- Promoting a subject to a Workflow revision is **out of scope for v1**.

### 1.2 Nested runs

`meta.invoke` (and similar) children live under the parent run’s workspace
and observability. In v1 they are **not** separate top-level Run rows in
list APIs. Optional later: link/promote child artifacts.

---

## 2. Identity

| Id | Form | Public? |
| -- | ---- | ------- |
| Tenant / workflow / workspace / run / revision / tip | UUID | Yes (API ids) |
| `hwfl_run_id` | Text from hwfl (e.g. `run-…`) | Yes; unique per tenant |
| Blob content | Hash (e.g. sha256) | Internal; exposed as opaque blob id if needed |

API path params use control-plane UUIDs for workflows/workspaces/runs.
Responses also include `hwfl_run_id` when assigned. Prefer one public run
id convention in handlers: **control-plane run UUID** in paths; include
`hwfl_run_id` in bodies.

---

## 3. Run status

Control-plane status (Postgres). Superset of hwfl `RunMeta.rmStatus`:

| Status | Set by | Meaning |
| ------ | ------ | ------- |
| `queued` | control plane | Job enqueued; driver not started |
| `starting` | worker | Claimed; materializing / building provider |
| `running` | worker / Observer | Machine executing |
| `paused` | Observer / outcome | Step gate or non-confirm pause |
| `awaiting_confirm` | Observer / outcome | Needs `approve` |
| `awaiting_choice` | Observer / outcome | Needs `choose` |
| `awaiting_input` | Observer / outcome | Needs `reply` (ask / chat) |
| `awaiting_extend` | Observer / outcome | Needs `extend` (agent `max_rounds`) |
| `completed` | Observer / outcome | Success |
| `failed` | Observer / outcome | Terminal failure |
| `cancelled` | control plane | Best-effort cancel (v0 may be limited) |

hwfl has no `queued` / `starting` / `cancelled` — those are control-plane
only. If FS meta and Postgres disagree while warm, **trust FS for the next
driver continue**; repair Postgres from outcome / `driverReadMeta` (lazy
reconcile). After tear-down, **trust last checkpointed** Postgres + blobs.

---

## 4. Workflow revision rules

- Creating a revision stores an **immutable** archive (tar/zip of the
  project tree: `project.json`, modules, skills, optional catalog).
- Edits always create a **new** revision; never mutate an existing blob.
- A run stores `workflow_revision_id` and must not silently switch
  revision mid-flight. Stale `project_hash` from hwfl surfaces as
  `stale_project` (fail closed).

### Phase 1 source kinds

| Source | Meaning |
| ------ | ------- |
| `upload` | Client-uploaded archive |
| `fixture` | Server-seeded example key |
| `local_path` | Dev-only import from configured allowlisted path |

Git clone can arrive in Phase 3+.

---

## 5. Workspace tip rules

- Tips are immutable archives once referenced by a run (copy-on-write /
  new tip id on mutation).
- Starting a run pins `workspace_tip_id` used as the initial sandbox tree
  (nullable = empty sandbox).
- On successful (or policy-selected) finish, worker may write a **new tip**
  from the final sandbox tree and link it on the run / workspace.
- Concurrent mutating runs must not share one live sandbox directory;
  use separate tips / workspaces.

---

## 6. Check

- `driverCheck` against a materialized revision (or unpacked blob).
- Cache `check_status` (`unknown` \| `ok` \| `failed`) and diagnostics on
  the revision (or workflow) row.
- Default: refuse `driverRun` when last check failed and `skip_check` is
  false.

---

## 7. Inputs

JSON object on `POST /runs` → `[(Ident, Value)]` for hwfl:

| JSON | Suggested `Value` |
| ---- | ----------------- |
| string | `VString` (FileRef coercion where typed) |
| number (integral) | `VInt` |
| number (float) | `VFloat` if exposed |
| bool | `VBool` |
| object | `VRecord` |
| array | `VList` |
| null | reject (document if `VUnit` ever allowed) |

Validate against module frontmatter inputs when possible; fail closed.
