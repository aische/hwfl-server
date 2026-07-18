# Specs

Normative documents for hwfl-server. Vision: [../idea.md](../idea.md).
Architecture: [../architecture.md](../architecture.md).

| Doc | Topic |
| --- | ----- |
| [00-overview.md](00-overview.md) | Purpose, locked decisions, phases, acceptance |
| [01-domain.md](01-domain.md) | Entities, statuses, instrument vs subject |
| [02-persistence.md](02-persistence.md) | Postgres, BlobStore, checkpoints |
| [03-runtime.md](03-runtime.md) | Sandbox lifecycle, Driver bridge, Observer |
| [04-api.md](04-api.md) | HTTP + SSE |
| [05-auth.md](05-auth.md) | Phase A bearer → Phase 3 users/keys |

When machine behaviour is unclear, hwfl code/tests win. When product
requirements drift, update these specs and log the decision.
