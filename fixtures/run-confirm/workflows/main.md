---
name: workflows/main
inputs: {}
outputs:
  ok: Bool
effects: [Human]
---

## body

```hwfl
fun main(_): { ok: Bool } =
  let ok = confirm { title = "Proceed?", detail = "phase1 demo" }
  { ok }
```
