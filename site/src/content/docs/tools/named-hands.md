# Named hands

Switch the workspace for one turn without moving the conversation or its journal. Each hand keeps its own files and processes.

## Override the default

Name each [hand](/docs/tools/remote-hands) with `id`. With multiple hands, choose a default when the session opens. This Node example needs `zeptos` on `PATH`, an OpenAI key and two existing directories named `cloud` and `local`.

```ts
// Run the middle turn locally, then return to the cloud workspace.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    hand({ command: 'zeptos hand --stdio -C cloud', id: 'cloud' }),
    hand({ command: 'zeptos hand --stdio -C local', id: 'local' }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})
const session = await client.session.create({
  hand: 'cloud', harness: 'codex', model: 'gpt-6.1-sol', orchestration: 'direct',
})
const prompt = 'Run pwd and report the directory.'
await session.wait(await session.send({ prompt }))
await session.wait(await session.send({ hand: 'local', prompt }))
await session.wait(await session.send({ prompt }))
await client.dispose()
```

## Send heavy work to another hand

Give a hand a `description`, and sessions on another hand offer the model `run_on_hand`. The model picks it for heavy work, such as a build or a full test run.

```ts
// Edit on the laptop, and let the model run the test suite on a build server.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    hand({ command: 'zeptos hand --stdio', id: 'laptop' }),
    hand({
      command: 'ssh build-server zeptos hand --stdio -C /srv/app',
      description: 'A Linux server with 32 cores and Docker, for builds and full test runs.',
      id: 'build-server',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})
const session = await client.session.create({
  hand: 'laptop', harness: 'codex', model: 'gpt-6.1-sol',
})
await session.wait(await session.send({ prompt: 'Fix the failing test, then run the suite.' }))
await client.dispose()
```

Both workspaces are clones of one git repository. The call copies uncommitted edits there and brings back the files the command changed. A file that also changed on the laptop keeps the laptop's version. Files git ignores stay on each machine.

A hand without an `id` can stand beside described ones. It runs every turn, also with `scope: 'isolate'`, and the described hands only take `run_on_hand` calls.

## Delegate on a hand

Each Claude child keeps the hand of its spawning turn, even after the parent switches back. `allowedTools` matches exact workspace tool names. An empty list denies all calls. Use separate sandboxes for separate trust boundaries because a shell can reach everything its process can access.

Compare the directory visits in [TypeScript](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/hand-switch.ts), [Zig with `--switch`](https://github.com/wevm/zeptos/blob/main/examples/hand.zig) and [Swift](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/HandSwitch/main.swift).
