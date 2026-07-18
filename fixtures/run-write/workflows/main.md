---
name: workflows/main
inputs: {}
outputs:
  ok: Bool
effects: [Write]
---

## body

```hwfl
fun main(_): { ok: Bool } =
  let _ = fs.write(path = "agent-out.txt", text = "coding-agent output")
  { ok = true }
```
