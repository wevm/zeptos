---
'zeptos': minor
---

Replaced `tools({ definitions, call })` with `tool()`, which takes one tool or a namespace of `actions` that a Code Mode cell calls as `tools.<name>.<action>(input)`, each with a Standard Schema input.

```diff
- tools({
-   call: () => 'Sunny, 21 °C',
-   definitions: [{ description: 'Returns the weather in a city.', inputSchema: { properties: { city: { type: 'string' } }, type: 'object' }, name: 'weather' }],
- })
+ tool({
+   description: 'Returns the weather in a city.',
+   input: z.object({ city: z.string() }),
+   name: 'weather',
+   run: () => 'Sunny, 21 °C',
+ })
```
