---
name: workflows/main
inputs: {}
outputs:
  ok: Bool
effects: [Human, Write]
---

## body

```hwfl
fun main(_): { ok: Bool } =
  let _ = fs.write(path = "agent-out.txt", text = "mid-run output")
  let _ = human.ask({
    prompt = "You>",
    detail = "Workspace written. Continue or /quit."
  })
  { ok = true }
```
