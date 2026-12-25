# Code Mode

On the Claude and Codex harnesses, the model calls tools from JavaScript cells through `exec` and `wait`. Set `orchestration: 'direct'` to call tools individually.

[zembed](https://github.com/wevm/zembed) runs cells in a `Sandbox` for TypeScript, Zig, and `zeptos`, and in process for Swift. Each session has its own sandbox, with files under `/workspace`, a shell, and Python, and `sandbox()` sets its limits. Without a workspace, `exec`'s description declares the sandbox's `tools.js`, `tools.py`, `tools.sh`, and `tools.fs` with Zembed's `sandbox.declarations()`. Extra `exec` calls queue when all slots are busy. A client from `zeptos` has `codeMode()` and `sandbox()` by default.

After a crash, a journaled cell [resumes](/docs/sessions/resume) from its last wait snapshot, or replays its script against the stored answers when the snapshot cannot thaw. The journal supplies earlier tool results and clock readings without repeating the calls.

```ts
// A codex session whose model calls the host's weather tool from a JavaScript cell.
import { Client } from 'zeptos'
import { tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      effect: 'none',
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: (input) => {
      process.stdout.write(`weather ${input.city}\n`)
      return 'Sunny, 21 °C'
    },
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'gpt-6.1-sol' })

// A cell is one `exec` call: its nested calls are not events of their own.
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(await session.send({ prompt: 'What is the weather in Paris?' }))
```

With `actions`, one `tool()` offers a namespace of the host's functions, which a cell calls as `tools.music.track(input)` and a direct call names `music__track`. Each action's Standard Schema, such as a Zod schema, becomes the JSON Schema the model reads, and each call validates against it before `run`. With `codeMode()` and no workspace, a cell reaches only those actions and its sandbox, and `sandbox({ module })` takes Zembed's `zembed-core-py.wasm` as a module import on Cloudflare Workers. Examples: [`music.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/music.ts) and [`music.zig`](https://github.com/wevm/zeptos/blob/main/examples/music.zig).

Examples: [`code-mode.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/code-mode.ts), [`code_mode.zig`](https://github.com/wevm/zeptos/blob/main/examples/code_mode.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/CodeModeCells/main.swift).

`sandbox({ files })` starts each session's sandbox with files under `/workspace`, as text or bytes, which cells read and edit, and an edit stays in that session's sandbox. A path outside `/workspace` refuses the session with `InvalidOptionError`. Examples: [`sandbox-files.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/sandbox-files.ts) and [`sandbox_files.zig`](https://github.com/wevm/zeptos/blob/main/examples/sandbox_files.zig).

`sandbox({ image })` gives every cell the globals of Zembed's `Image.build`, such as a game's `room` whose methods call the host's actions. A checkpoint restores only with the same image bytes, so pair a new image with a new `resourceId`. Examples: [`image.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/image.ts) and [`image.zig`](https://github.com/wevm/zeptos/blob/main/examples/image.zig).
