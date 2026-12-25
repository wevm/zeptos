# Resume

A session opened with the id of one in the store resumes it. A tool call that a crash cut off ends with an interrupted result instead of running twice, and a request cancelled before the crash stays cancelled:

```ts
// After a crash, a session opened with the same id picks its request up.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The job is a direct Bash call, whose journaled intent the second session resumes.
const first = await client.session.create({ id: 'main', orchestration: 'direct' })
const job = await first.send({ prompt: 'Run the long job', requestId: 'job' })

// Stop once the call's intent is in the journal, as a killed process would.
for await (const event of first.events(job)) if (event.type === 'tool.call') break
await first.dispose()

const second = await client.session.create({ id: 'main', orchestration: 'direct' })
const finished = await second.wait({ requestId: 'job' })
```

`zeptos exec --resume ID PROMPT` does the same for a saved `zeptos` session. Examples: [`resume.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/resume.ts), [`resume.zig`](https://github.com/wevm/zeptos/blob/main/examples/resume.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Resume/main.swift).

A Code Mode cell that a crash cut off thaws from the snapshot of its last wait and runs on under its cell id, which `wait` reads. When that snapshot is missing or does not thaw, the cell replays its script against the answers the journal stored. The journal answers each nested call the cell already made, so none runs twice.

Requests queued behind a running turn come back with the session too. `zeptos` drops the tail of a journal that a crash cut, and refuses one with a damaged frame before a sound one. `--salvage` keeps the records before the damage, and copies the whole file to `ID.journal.corrupt`:

```sh
# Keep what the journal holds before its first damaged frame, then go on
zeptos exec --resume SESSION --salvage 'Check what the last turn did'
```
