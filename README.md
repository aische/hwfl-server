# hwfl-server

Remote control plane for [hwfl](../hwfl) workflows: HTTP + SSE over
`Hwfl.Driver`, with Postgres + BlobStore as the durable system of record
and ephemeral sandboxes for execution.

## Docs

| Doc | Role |
| --- | ---- |
| [docs/idea.md](docs/idea.md) | Vision / requirements |
| [docs/architecture.md](docs/architecture.md) | Layers and boundaries |
| [docs/spec/](docs/spec/) | Normative plan and specs |
| [docs/STATUS.md](docs/STATUS.md) | Current focus |
| [docs/TASKS.md](docs/TASKS.md) | Active backlog |

## Status

Planning complete; implementation not started (Phase 0 next). See
[docs/STATUS.md](docs/STATUS.md).

## Dependency

hwfl is not on Hackage yet. Use the sibling checkout at `../hwfl`
([docs/hwfl-reference.md](docs/hwfl-reference.md)).
