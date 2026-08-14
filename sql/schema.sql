-- Full schema for early development. Wipe the Postgres volume and re-apply
-- when this file changes (no versioned migration runner yet).

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE tenants (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slug       text NOT NULL UNIQUE,
  name       text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz NULL,
  CONSTRAINT tenants_slug_nonempty CHECK (length(slug) > 0)
);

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
  blob_id         text NOT NULL,
  source          text NOT NULL,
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
  current_tip_id  uuid NULL,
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
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id               uuid NOT NULL REFERENCES tenants(id),
  workflow_id             uuid NOT NULL REFERENCES workflows(id),
  workflow_revision_id    uuid NOT NULL REFERENCES workflow_revisions(id),
  workspace_id            uuid NOT NULL REFERENCES workspaces(id),
  workspace_tip_id        uuid NULL REFERENCES workspace_tips(id),
  result_workspace_tip_id uuid NULL REFERENCES workspace_tips(id),
  hwfl_run_id             text NULL,
  status                  text NOT NULL DEFAULT 'queued',
  project_hash            text NULL,
  entry                   text NULL,
  inputs                  jsonb NOT NULL DEFAULT '{}'::jsonb,
  provider_name           text NOT NULL DEFAULT 'mock',
  mode                    text NOT NULL DEFAULT 'run',
  skip_check              boolean NOT NULL DEFAULT false,
  cost_enabled            boolean NOT NULL DEFAULT false,
  client_request_id       text NULL,
  error_code              text NULL,
  error_message           text NULL,
  confirm_title           text NULL,
  confirm_detail          text NULL,
  choice_options          jsonb NULL,
  outcome_summary         jsonb NULL,
  snapshot_seq            int NULL,
  meta_blob_id            text NULL,
  snapshot_blob_id        text NULL,
  spans_blob_id           text NULL,
  events_blob_id          text NULL,
  last_span_name          text NULL,
  llm_span_count          int NOT NULL DEFAULT 0,
  hwfl_version            text NULL,
  worker_id               text NULL,
  sandbox_path            text NULL,
  started_at              timestamptz NULL,
  finished_at             timestamptz NULL,
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  deleted_at              timestamptz NULL,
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

INSERT INTO tenants (slug, name)
VALUES ('default', 'Default')
ON CONFLICT (slug) DO NOTHING;
