---
name: workflows/main
inputs: {}
outputs:
  text: String
  rounds: Int
effects: [Read, Write, Net]
---

## system

Use tools until done.

## body

```hwfl
fun main(_): { text: String, rounds: Int } =
  let _ = fs.write(path = "note.txt", text = "extend me")
  let result = llm.agent(
    system = @system,
    prompt = "read note",
    tools = [tool(fs.read)],
    model = "gpt-5",
    max_rounds = 1
  )
  { text = result.text, rounds = result.rounds }
```
