# Project documentation

Start sessions from [STATUS.md](STATUS.md) and [TASKS.md](TASKS.md).
Vision lives in [idea.md](idea.md).

## Doc map

| File | Purpose |
| ---- | ------- |
| [idea.md](idea.md) | Vision, goals, non-goals |
| [STATUS.md](STATUS.md) | Current focus (rewrite often) |
| [TASKS.md](TASKS.md) | Active backlog only |
| [architecture.md](architecture.md) | Layers, components, boundaries |
| [hwfl-reference.md](hwfl-reference.md) | Sibling hwfl checkout (not on Hackage) |
| [log/](log/) | Decision / milestone log |
| [spec/](spec/) | Normative specification |

## Documentation workflow

- Start sessions from `STATUS.md` + `TASKS.md`
- Code and tests own behaviour; don’t edit specs for every tweak
- On meaningful finish: rewrite STATUS, trim TASKS, log decisions
- Archive completed task batches to `log/archive/`
