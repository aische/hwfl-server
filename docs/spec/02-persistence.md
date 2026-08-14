# Spec 02 — Persistence

Postgres + BlobStore are the **system of record**. Sandbox FS is execution
scratch (see [03-runtime.md](03-runtime.md)).

---

## 1. BlobStore

### 1.1 Interface (conceptual)

```text
putArchive  :: ByteString -> IO BlobId      -- content-addressed
getArchive  :: BlobId -> IO ByteString
exists      :: BlobId -> IO Bool
delete      :: BlobId -> IO ()              -- GC only; respect refcounts/age
```

MVP backend: files under `{DATA_ROOT}/blobs/{hash…}` (shard by prefix).
Later: S3-compatible without changing call sites.

### 1.2 What is stored as blobs

| Artifact | When written |
| -------- | ------------ |
| Workflow revision archive | On revision create |
| Workspace tip archive | On tip create / post-run archive |
| Snapshot (redacted for HTTP; raw may be stored server-side with care) | On pause / finish / periodic checkpoint |
| Spans / events segments | Append/checkpoint during run and on pause/finish |

Prefer storing **redacted** snapshot/span payloads for anything that might
be served; if raw is retained for resume rehydration, never expose it via
HTTP without redaction.

### 1.3 Layout on disk (MVP)

```text
{DATA_ROOT}/
  blobs/
    ab/cd/{fullhash}          # opaque content
  sandboxes/
    {tenant_id}/{run_id}/     # warm temp only; deletable
  scratch/                    # upload unpack
```

Clients never supply absolute paths. All roots resolve under `DATA_ROOT`.

---

## 2. Postgres conventions

- PKs: `uuid`, `gen_random_uuid()` (`pgcrypto`)
- Timestamps: `timestamptz` UTC, default `now()`
- Soft delete: `deleted_at` where listable entities need it
- Tenant isolation: tenant-owned rows include `tenant_id`; queries always
  constrain from auth context
- JSON: `jsonb` for inputs, diagnostics, small summaries

---

## 3. DDL — Phase 0 / 1

Illustrative full schema for early development. Status strings must stay
aligned with [01-domain.md](01-domain.md). Edit `sql/schema.sql` in place;
see §8 for wipe-and-reapply.

```sql
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE tenants (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug       text NOT NULL UNIQUE,
  name       text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz NULL,
  CONSTRAINT tenants_slug_nonempty CHECK (length(slug) > 0)
);

-- Seed: slug = 'default'

CREATE TABLE workflows (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL REFERENCES tenants(id),
  name       text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz NULL,
  CONSTRAINT workflows_name_nonempty CHECK (length(name) > 0)
);

CREATE INDEX workflows_tenant_created_idx
  ON workflows (tenant_id, created_at DESC)
  WHERE deleted_at IS NULL;

CREATE TABLE workflow_revisions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid NOT NULL REFERENCES tenants(id),
  workflow_id     uuid NOT NULL REFERENCES workflows(id),
  blob_id         text NOT NULL,          -- BlobStore id / hash
  source          text NOT NULL,          -- upload | fixture | local_path
  entry_path      text NULL,
  check_status    text NOT NULL DEFAULT 'unknown',
  last_check_at   timestamptz NULL,
  last_check_error jsonb NULL,
  hwfl_version    text NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT workflow_revisions_source_check CHECK (
    source IN ('upload', 'fixture', 'local_path', 'git')
  ),
  CONSTRAINT workflow_revisions_check_status_check CHECK (
    check_status IN ('unknown', 'ok', 'failed')
  )
);

CREATE INDEX workflow_revisions_workflow_idx
  ON workflow_revisions (workflow_id, created_at DESC);

CREATE TABLE workspaces (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid NOT NULL REFERENCES tenants(id),
  name            text NULL,
  current_tip_id  uuid NULL,              -- FK added after tips
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  deleted_at      timestamptz NULL
);

CREATE TABLE workspace_tips (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id),
  workspace_id  uuid NOT NULL REFERENCES workspaces(id),
  blob_id       text NOT NULL,
  parent_tip_id uuid NULL REFERENCES workspace_tips(id),
  created_at    timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE workspaces
  ADD CONSTRAINT workspaces_current_tip_fk
  FOREIGN KEY (current_tip_id) REFERENCES workspace_tips(id);

CREATE TABLE runs (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id              uuid NOT NULL REFERENCES tenants(id),
  workflow_id            uuid NOT NULL REFERENCES workflows(id),
  workflow_revision_id   uuid NOT NULL REFERENCES workflow_revisions(id),
  workspace_id           uuid NOT NULL REFERENCES workspaces(id),
  workspace_tip_id       uuid NULL REFERENCES workspace_tips(id),
  result_workspace_tip_id uuid NULL REFERENCES workspace_tips(id),
  hwfl_run_id            text NULL,
  status                 text NOT NULL DEFAULT 'queued',
  project_hash           text NULL,
  entry                  text NULL,
  inputs                 jsonb NOT NULL DEFAULT '{}'::jsonb,
  provider_name          text NOT NULL DEFAULT 'mock',
  mode                   text NOT NULL DEFAULT 'run',
  skip_check             boolean NOT NULL DEFAULT false,
  cost_enabled           boolean NOT NULL DEFAULT false,
  client_request_id      text NULL,
  error_code             text NULL,
  error_message          text NULL,
  confirm_title          text NULL,
  confirm_detail         text NULL,
  choice_options         jsonb NULL,
  -- reuse confirm_* for choice title/detail and ask prompt/detail
  outcome_summary        jsonb NULL,
  snapshot_seq           int NULL,
  meta_blob_id           text NULL,
  snapshot_blob_id       text NULL,
  spans_blob_id          text NULL,
  events_blob_id         text NULL,
  last_span_name         text NULL,
  llm_span_count         int NOT NULL DEFAULT 0,
  hwfl_version           text NULL,
  worker_id              text NULL,
  sandbox_path           text NULL,       -- warm only; NULL when cold
  started_at             timestamptz NULL,
  finished_at            timestamptz NULL,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now(),
  deleted_at             timestamptz NULL,
  CONSTRAINT runs_status_check CHECK (
    status IN (
      'queued', 'starting', 'running', 'paused',
      'awaiting_confirm', 'awaiting_choice', 'awaiting_input',
      'awaiting_extend',
      'completed', 'failed', 'cancelled'
    )
  ),
  CONSTRAINT runs_mode_check CHECK (mode IN ('run', 'step')),
  CONSTRAINT runs_tenant_hwfl_run_id_unique UNIQUE (tenant_id, hwfl_run_id)
);

CREATE UNIQUE INDEX runs_tenant_client_request_unique
  ON runs (tenant_id, client_request_id)
  WHERE client_request_id IS NOT NULL AND deleted_at IS NULL;

CREATE INDEX runs_tenant_created_idx
  ON runs (tenant_id, created_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX runs_tenant_status_idx
  ON runs (tenant_id, status)
  WHERE deleted_at IS NULL;

CREATE TABLE approve_events (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id      uuid NOT NULL REFERENCES tenants(id),
  run_id         uuid NOT NULL REFERENCES runs(id),
  hwfl_run_id    text NOT NULL,
  approved       boolean NOT NULL,
  actor_user_id  uuid NULL,
  actor_label    text NULL,
  confirm_title  text NULL,
  confirm_detail text NULL,
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX approve_events_run_idx
  ON approve_events (run_id, created_at DESC);
```

---

## 4. DDL — Phase 2 (jobs)

```sql
CREATE TABLE jobs (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id),
  kind          text NOT NULL,
  status        text NOT NULL DEFAULT 'pending',
  run_id        uuid NULL REFERENCES runs(id),
  payload       jsonb NOT NULL DEFAULT '{}'::jsonb,
  attempts      int NOT NULL DEFAULT 0,
  max_attempts  int NOT NULL DEFAULT 8,
  last_error    text NULL,
  locked_by     text NULL,
  locked_at     timestamptz NULL,
  run_after     timestamptz NOT NULL DEFAULT now(),
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  finished_at   timestamptz NULL,
  CONSTRAINT jobs_kind_check CHECK (
    kind IN ('start_run', 'resume_run', 'step_run', 'approve_run')
  ),
  CONSTRAINT jobs_status_check CHECK (
    status IN ('pending', 'running', 'succeeded', 'failed', 'dead')
  )
);

CREATE INDEX jobs_claim_idx
  ON jobs (status, run_after, created_at)
  WHERE status = 'pending';

CREATE UNIQUE INDEX jobs_one_active_per_run
  ON jobs (run_id)
  WHERE run_id IS NOT NULL AND status IN ('pending', 'running');
```

Claim with `FOR UPDATE SKIP LOCKED` (standard pattern). At-least-once
delivery is OK (hwfl host ops are at-least-once on resume).

---

## 5. DDL — Phase 3 (auth) — sketch

`users`, `api_keys` (hash only), FK from `approve_events.actor_user_id`.
See [05-auth.md](05-auth.md).

---

## 6. Checkpoint rules

Workers / Observer adapters **must** persist:

| Trigger | Persist |
| ------- | ------- |
| Job claimed | `status = starting` |
| `driverRun` entered | `running`, `started_at`, `hwfl_run_id`, `sandbox_path` |
| Span close (optional cadence) | append spans segment blob; update `llm_span_count` / `last_span_name` |
| `ObsPaused` | status + `confirm_*`; snapshot blob; spans blob; keep `sandbox_path` |
| `ObsFinished` | terminal status; snapshot/spans; clear `sandbox_path` after tear-down; optional `result_workspace_tip_id` |
| Outcome returned | `snapshot_seq`, `outcome_summary` (small, redacted) |

Crash recovery: if process dies with warm sandbox missing, rehydrate
revision blob + workspace tip blob + last snapshot blob into a new sandbox
directory, then `driverResume` / `driverApprove` as appropriate.

---

## 7. Retention / GC (defaults)

| Object | Policy |
| ------ | ------ |
| Soft-deleted workflows/workspaces | Hard-delete blobs + rows after 7 days |
| Completed run artifacts | ≥ 30 days |
| Succeeded/dead jobs | Purge after 14 days |
| Approve events | ≥ 1 year |
| Orphan blobs | GC when unreferenced |

Never GC blobs still referenced by non-deleted revisions, tips, or runs.
Never delete a warm sandbox for `running` / `paused` / `awaiting_confirm`
/ `awaiting_choice` / `awaiting_input` / `awaiting_extend`
except via explicit TTL policy that checkpoints first.

---

## 8. Schema evolution (early development)

**No versioned migrations yet.** Maintain a single `sql/schema.sql` that is
the full current schema (sections §3–§5 above grow into that file as
phases land). Seed `tenants` (`slug = default`) in the same file.

When the schema changes:

1. `docker compose down -v` (drops the Postgres volume)
2. `docker compose up -d`
3. Re-apply `sql/schema.sql` (app startup helper or `psql -f`)

Local data loss is expected and acceptable in this phase. Introduce a
migration runner only when shared/staging data must survive schema edits.
