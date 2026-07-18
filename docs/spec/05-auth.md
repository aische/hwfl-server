# Spec 05 — Auth and tenancy

---

## 1. Phase A (MVP)

- Single seeded tenant: `slug = default`.
- Shared bearer token from config (`HWFL_SERVER_AUTH_TOKEN`).
- Clients send `Authorization: Bearer <token>`.
- All created rows stamp `tenant_id = default`.
- `approve_events.actor_label` may be `bearer:default` (or token name).
- No per-user isolation yet — anyone with the token is an operator of the
  default tenant.

Still **structure** schema and queries with `tenant_id` so Phase 3 does
not require a rewrite.

### Public unauthenticated

- `GET /health`
- `GET /ready` (optional: keep unauthenticated for probes only)

Everything under `/api/v1` requires a valid bearer.

---

## 2. Phase 3 (target)

- `users` per tenant; `api_keys` store **hash only** (sha256), plus prefix
  for UI, scopes, revoke.
- Optional OIDC later; API keys remain for agents/CI.
- Every list/get/mutate constrains `tenant_id` from auth context — never
  trust client-supplied tenant id alone.
- Approve endpoints require a principal; write `actor_user_id` when known.

### Ownership (Phase 3+)

Workflows, workspaces, and runs are tenant-scoped. Finer per-user ACLs
can start as “creator user_id” columns; group/org roles can follow.

---

## 3. Secrets

| Secret | Storage |
| ------ | ------- |
| Phase A bearer | Server config / env |
| LLM provider keys | Server env / secret store; never in blobs served to clients |
| API key raw tokens | Shown once at creation; only hash at rest |

Redaction: spans/show/snapshot HTTP paths must not leak provider keys or
sensitive JSON keys (align with hwfl `redactJson` behaviour).

---

## 4. Threat notes (v1)

- Path APIs must resolve under BlobStore / sandbox roots — no client
  absolute paths.
- Upload archives: size limits, reject link escapes on extract.
- Rate-limit and concurrent-run caps land in Phase 3; still set a global
  worker cap in Phase 2.
