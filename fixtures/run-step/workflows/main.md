---
name: workflows/main
inputs: {}
outputs:
  texts: "List<{ text: String }>"
effects: [Read, Parallel]
---

## body

```hwfl
fun main(_): { texts: List<{ text: String }> } =
  let texts =
    par(max = 2) for p in ["a.txt", "b.txt", "c.txt"] {
      fs.read(p)
    }
  { texts }
```
