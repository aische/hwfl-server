# Empty project scaffold

Copy this folder into a new repository (or rename it to become the repo).
Fill `docs/idea.md`, then grow specs and code from there.

```bash
# From a new empty git repo:
cp -R /path/to/empty-project/docs ./docs
cp -R /path/to/empty-project/.cursor ./.cursor
```

## What you get

| Path | Role |
| ---- | ---- |
| `docs/idea.md` | Vision — fill this first |
| `docs/STATUS.md` | Current focus (rewrite often) |
| `docs/TASKS.md` | Active backlog only |
| `docs/architecture.md` | Layers / boundaries (optional early) |
| `docs/log/` | Decision / milestone log |
| `docs/log/archive/` | Completed task batches |
| `docs/spec/` | Normative specs (add after the idea settles) |
| `.cursor/rules/` | Always-on doc workflow for agents |
| `.cursor/skills/` | End-of-session handoff skill |

## Kickoff sequence

1. Write `docs/idea.md` (problem, goals, non-goals).
2. Sketch `docs/architecture.md` if boundaries matter.
3. Add files under `docs/spec/` as requirements firm up.
4. Keep `STATUS.md` / `TASKS.md` as the session entry point.
5. Say "handoff" (or use the session-handoff skill) when wrapping up.
