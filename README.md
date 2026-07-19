# hwfl-server

Remote control plane for [hwfl](https://github.com/aische/hwfl) workflows:
HTTP + SSE over `Hwfl.Driver`, with Postgres + BlobStore as the durable
system of record and ephemeral sandboxes for execution.

## Quick start

```bash
docker compose up -d
# first time / after schema change: wipe volume then re-apply
# docker compose down -v && docker compose up -d
# cabal run will apply sql/schema.sql if tenants is missing
#
# Integration tests use database hwfl_server_test (created on first
# volume init via docker/init). For an existing volume:
#   psql postgres://hwfl:hwfl@localhost:5433/postgres \
#     -c 'CREATE DATABASE hwfl_server_test OWNER hwfl;'

cp .env.example .env   # or edit .env (gitignored)
# For provider=simple: put API keys in .env and ensure model-catalog.json
# exists at HWFL_SERVER_MODEL_CATALOG (default: ./model-catalog.json), or
# include model-catalog.json in the uploaded workflow revision.
# Optional: HWFL_SERVER_LLM_DUMP=true writes llm-simple JSON under ./dumps.
cabal run hwfl-server
```

Tests (separate DB; does not touch `hwfl_server`):

```bash
cabal test hwfl-server-test
```

Smoke:

```bash
curl -s http://127.0.0.1:8080/health
curl -s http://127.0.0.1:8080/ready
curl -s -X POST http://127.0.0.1:8080/api/v1/check \
  -H "Authorization: Bearer dev-token" \
  -H "Content-Type: application/json" \
  -d '{"fixture_key":"check-project"}'
```

## Docs

| Doc | Role |
| --- | ---- |
| [docs/idea.md](docs/idea.md) | Vision / requirements |
| [docs/architecture.md](docs/architecture.md) | Layers and boundaries |
| [docs/spec/](docs/spec/) | Normative plan and specs |
| [docs/STATUS.md](docs/STATUS.md) | Current focus |
| [docs/TASKS.md](docs/TASKS.md) | Active backlog |

## Dependency

[hwfl](https://github.com/aische/hwfl) is not on Hackage yet.
`cabal.project` expects a **sibling** checkout at `../hwfl` (clone both
repos next to each other). Details:
[docs/hwfl-reference.md](docs/hwfl-reference.md).
