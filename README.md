<h1 align="center">zeptos</h1>

<p align="center">
  Tiny, fast coding agents in Zig.
</p>

<!-- The project score of the last Uphill run on main, which the verify workflow publishes to GitHub Pages. -->
<p align="center">
  <a href="https://wevm.github.io/zeptos/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zeptos/uphill/main/badges/score.svg"></a>
</p>

<p align="center">
  <a href="#features">Features</a> · <a href="#quickprompt">Quickprompt</a> · <a href="#install">Install</a> · <a href="#usage">Usage</a> · <a href="#walkthrough">Walkthrough</a> · <a href="#development">Development</a> · <a href="#license">License</a>
</p>

## Features

- [**Requests**](#requests): send, queue, steer, wait for, and cancel requests
- [**Attachments**](#attachments): images and PDFs the model reads with a prompt
- [**Session logs**](#session-logs): every event in a store, such as SQLite or Postgres
- [**Resume**](#resume): a session reopened on its store goes on where it stopped
- [**Yield**](#yield): a turn stops at a safe point before a time limit, and the next process continues it
- [**Inbox**](#inbox): prompts for a session that another process runs
- [**Shared sessions**](#shared-sessions): one session on every device of a user, local-first, with a server as its source of truth
- [**Channels**](#channels): live text and presence between devices, through the server
- [**Model switching**](#model-switching): later requests on another model, with the whole conversation
- [**Reasoning effort**](#reasoning-effort): the effort the model spends, in place of its default
- [**Structured output**](#structured-output): answers that follow a JSON Schema
- [**Providers**](#providers): more than 300 model vendors, Ollama, or a custom endpoint, with the cost of each request
- [**Subscription plans**](#subscription-plans): a Claude or ChatGPT subscription in place of an API key
- [**Claude Code**](#claude-code): turns on the login of the installed `claude`, with the session's tools
- [**Events**](#events): typed events in one versioned wire format
- [**Trajectories**](#trajectories): a session as a Harbor ATIF trajectory
- [**Streaming**](#streaming): text and tool input as the model writes them
- [**Code Mode**](#code-mode): the model calls its tools from JavaScript cells
- [**Sandbox**](#sandbox): files, a shell, and Python beside each session's cells
- [**Sandbox files**](#sandbox-files): files under `/workspace` each session's sandbox starts with
- [**Sandbox images**](#sandbox-images): globals every cell starts with, from Zembed's `Image.build`
- [**Custom agents**](#custom-agents): the host's prompts and tools, with none of the harness's
- [**Tool actions**](#tool-actions): a namespace of the host's functions that cells call as `tools.music.track`
- [**Retries**](#retries): failed model calls sent again after a backoff
- [**Local models**](#local-models): free sessions on a local model through `zeptos-sim`
- [**Plugins**](#plugins): typed namespaces on the client and on each session
- [**Host tools and permissions**](#host-tools-and-permissions): tools the host runs, and a permit before each call
- [**Hooks**](#hooks): `client.on` listeners around tool calls, on a prompt, and at a turn's end, which deny, rewrite, or add context
- [**MCP servers**](#mcp-servers): the tools of MCP servers over stdio or HTTP, framed as Claude Code and Codex CLI frame them
- [**Workspaces**](#workspaces): Read, Write, Edit, and Bash in a directory, with background commands
- [**Rules and skills**](#rules-and-skills): `AGENTS.md`, `CLAUDE.md`, and skills, found as Claude Code and Codex CLI find them
- [**Parallel tools**](#parallel-tools): a reply's reads run beside each other, and with one option every call does
- [**Compaction**](#compaction): history summarized before it outgrows the context window
- [**Agent tree**](#agent-tree): the model starts agents, each a session of its own
- [**Voice**](#voice): talk to a session through GPT-Live or Gemini Live
- [**Remote hands**](#remote-hands): tool calls on another machine
- [**Command line**](#command-line): `zeptos exec`, one turn from a 16 MB binary
- [**Proofs**](#proofs): every stateful core is model-checked in TLA+

Every example below is an excerpt of a program in [`bindings/ts/examples/`](./bindings/ts/examples) or [`examples/`](./examples), and `pnpm test` and `zig build examples` run each one against `zeptos-mock`.

## Quickprompt

Prompt an agent:

```txt
Read https://github.com/wevm/zeptos#readme, then show me how to host a coding agent with zeptos.
```

## Install

```bash
npm i zeptos
```

```bash
pnpm i zeptos
```

```bash
bun i zeptos
```

## Usage

### TypeScript

A client holds the providers, the store, and the plugins its sessions share. A session is one conversation with an agent:

```ts
// One session on Anthropic, and one request with its answer streamed to stdout.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'Explain what a monad is' })
for await (const event of session.events(request))
  if (event.type === 'assistant.delta') process.stdout.write(event.payload.text)
```

On Node, Bun, and Deno, the client's default plugins offer the agent Read, Write, Edit, and Bash in the current directory. `zeptos/lite` has the same API without them.

### Zig

The `zeptos` Zig module has the same API. Zig has no event loop, so `session.next` returns each event, and null once the request ends:

```zig
// One session on Anthropic, and one request with its answer streamed to stdout.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ANTHROPIC_API_KEY"),
            .base_url = env.get("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
    });
    defer client.deinit();

    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;

    _ = try session.send(.{ .prompt = "Explain what a monad is" });
    while (try session.next()) |event| switch (event.payload) {
        .assistant_delta => |delta| {
            try out.writeAll(delta.text);
            try out.flush();
        },
        else => {},
    };
}
```

### Swift

The `Zeptos` Swift package has the same API on macOS 14 and iOS 17, over the engine linked as a static library. On macOS, `Client.create` gives each session the workspace plugin in the working directory. `zig build swift` builds `Zeptos.xcframework`, which the package in `bindings/swift` links with Zembed's Swift package. The [example](bindings/swift/Examples/Ping/main.swift) runs against `zeptos-mock` in `swift test`:

```swift
// A client on Anthropic, with the key from the environment.
let client = try await Client.create(
  .init(
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

// The answer streams to stdout as each delta arrives.
let request = try await session.send(.init(prompt: "Explain what a monad is"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .assistantDelta(delta) = event.payload {
    FileHandle.standardOutput.write(Data(delta.text.utf8))
  }
}
```

Swift hosts can save events, requests, statuses and tree nodes with `Codable`, as in the [structured output example](bindings/swift/Examples/StructuredOutput/main.swift). For JSON that needs its original key order, use `JSON.parse` and `text`.

### Command line

`zeptos exec` runs one request in the current directory:

```sh
# The answer on stdout, one line per tool call on stderr
ANTHROPIC_API_KEY=… zeptos exec 'Fix the failing test'

# The same request as JSON events, one per line
ANTHROPIC_API_KEY=… zeptos exec --json 'Fix the failing test'
```

## Walkthrough

### Requests

A session runs one request at a time. A prompt sent while one runs waits as `queued`, and with `steer` it joins the running request's next model call. `wait`, `get`, and `cancel` take a request or its `requestId`, and sending a `requestId` again returns the request already sent:

```ts
// Send a prompt while another runs: it waits as queued, or with steer joins the running request.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })
// Once the first request runs a tool, send the second beside it.
for await (const event of session.events(first)) if (event.type === 'tool.call') break

const steer = process.argv[2] === 'steer'
const second = await session.send({ prompt: 'Then summarize it', requestId: 'second', steer })

const finished = await session.wait(first) // or { requestId: 'first' }
```

Examples: [`queue.ts`](./bindings/ts/examples/queue.ts), [`queue.zig`](./examples/queue.zig), and the [Swift example](./bindings/swift/Examples/Queue/main.swift).

### Attachments

`attachments` sends up to 20 PNG, JPEG, GIF, WebP, or PDF files with a prompt, as base64, and the model reads them before its text. `input.accepted` names each file by its media type, name, and SHA-256, so the log holds no file bytes:

```ts
// Send a file with a prompt: a PNG or a PDF, as base64.
import * as Fs from 'node:fs/promises'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

/** A 1x1 PNG, for a run without a file. */
const dot =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const path = process.argv[2]
const attachment = path
  ? {
      data: (await Fs.readFile(path)).toString('base64'),
      mediaType: path.endsWith('.pdf') ? ('application/pdf' as const) : ('image/png' as const),
      name: Path.basename(path),
    }
  : { data: dot, mediaType: 'image/png' as const }
const request = await session.send({ attachments: [attachment], prompt: 'What is in this file?' })
```

Examples: [`attachments.ts`](./bindings/ts/examples/attachments.ts), [`attachments.zig`](./examples/attachments.zig), and the [Swift example](./bindings/swift/Examples/Attachments/main.swift).

### Session logs

Every event goes to the client's store under `log/<session id>`, in order. The default store is `Store.memory()`. `Store.sqlite`, `Store.postgres`, and `Store.durableObject` keep the logs in a database, and `Store.from({ append, read })` adapts any other:

```ts
// Sessions in a SQLite file, which a later client resumes.
import { DatabaseSync } from 'node:sqlite'
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const database = new DatabaseSync(process.argv[2] ?? 'agent.db')
const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.sqlite(database),
})

const session = await client.session.create({ id: 'main' })

const hello = await session.wait(await session.send({ prompt: 'Say hello' }))

const log = await client.store.read('log/main', 0, 100) // the events as the engine wrote them
```

In Zig, `store.Sqlite` and `store.Postgres` keep the same tables, so either binding resumes a session the other wrote. Both SQLite stores switch the file to WAL mode, so processes that share it do not starve each other. Examples: [`sqlite.ts`](./bindings/ts/examples/sqlite.ts), [`postgres.ts`](./bindings/ts/examples/postgres.ts), [`sqlite.zig`](./examples/sqlite.zig), [`server.zig`](./examples/server.zig) on Postgres, and the Swift [`SQLiteStore`](./bindings/swift/Examples/SQLiteStore/main.swift) and [`PostgresStore`](./bindings/swift/Examples/PostgresStore/main.swift).

### Stop a turn

`session.cancel` stops a running request, and the next prompt tells the model that the turn was interrupted. For a turn that the host ends itself, `note: false` leaves that out:

```ts
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create()

const { requestId } = await session.send({ prompt: 'Which database should I use?' })
// The host has read enough once the reply begins.
for await (const event of session.events({ requestId })) if (event.type === 'assistant.delta') break
await session.cancel({ note: false, requestId })
```

Examples: [`stop.ts`](./bindings/ts/examples/stop.ts) and [`stop.zig`](./examples/stop.zig).

### Resume

A persistent session commits `send`, `move`, `replace`, `steer` and `cancel` before it reports success, including inbox replies and `zeptos send`. For a running request, `cancel` commits the stop request. Use `wait` for the outcome. The next prompt tells the model that the turn before it was interrupted, except on the `plain` harness.

Before an upgrade, finish interrupted turns that use hands or host tools. Older journals lack the target identity that recovery now checks. Until a named hand confirms the interrupted turn's workspace, `cancel` for that turn reports `busy`.

Reopening the same session restores queued, cancelled and steered requests from the journal even if the event log lacks their results. It also reports the end of a turn that a crash kept out of the event log. A pending steer joins the next new model call once. A tool call that a crash cut off reports an interruption instead of running twice.

A turn that stops six processes does not run again. The seventh ends it as `run.failed` with the code `crashes`, sends no model call, and goes on with the next request. Only a session on a client store counts them:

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

`zeptos exec --resume ID PROMPT` does the same for a saved `zeptos` session. Examples: [`resume.ts`](./bindings/ts/examples/resume.ts), [`resume.zig`](./examples/resume.zig), and the [Swift example](./bindings/swift/Examples/Resume/main.swift).

The brain restores a Code Mode cell from its checkpoint at a nested action. If the checkpoint is missing or incompatible after an upgrade, the brain replays the source against recorded answers and clock readings. Replay requires the original run id.

The brain reuses each recorded result. If the journal holds only the intent, the cell receives an interruption with an unknown outcome. The brain never sends that action again. A cell with no recorded action can be lost.

Requests queued behind a running turn come back with the session too. `zeptos` drops the tail of a journal that a crash cut, and refuses one with a damaged frame before a sound one. `--salvage` keeps the records before the damage, and copies the whole file to `ID.journal.corrupt`, or to `ID.journal.corrupt.N` when an earlier copy is there:

```sh
# Keep what the journal holds before its first damaged frame, then go on
zeptos exec --resume SESSION --salvage 'Check what the last turn did'
```

### Yield

`yield()` stops a session's running turn before its next model call, with every record stored, and the `deadline` option does it at a set time. A session created later on the store continues the turn, with no repeated model call and no cut tool call:

```ts
// A session stops at a safe point, and the next process continues its request
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// Yield on its own a minute before a five-minute time limit.
const first = await client.session.create({ deadline: Date.now() + 4 * 60_000, id: 'main' })
await first.send({ prompt: 'Run the job', requestId: 'job' })

// Stop at the next safe point now. The session disposes.
await first.yield()
```

`zeptos exec --deadline MS` yields once MS ms have passed, and so does a SIGTERM. Either exits 3, and `zeptos exec --resume ID` without a prompt continues the turn:

```sh
# Stop at the next safe point after four minutes, then continue in the next process
zeptos exec --deadline 240000 'Run the job'
zeptos exec --resume SESSION
```

Examples: [`yield.ts`](./bindings/ts/examples/yield.ts), [`yield.zig`](./examples/yield.zig), and the [Swift example](./bindings/swift/Examples/YieldSession/main.swift).

### Inbox

A session holds a lease in the store when created with `inbox: true` or on a client with its own store, and `inbox: false` opts out. `client.inbox.send` from any process on the same store queues a prompt for it and returns the answer, as `zeptos send` does, or `unowned` when no process holds the lease. A session whose lease another process took closes before its next operation:

```ts
// Queue a prompt for the process that runs session main, or run it here when none does.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const answer = await client.inbox.send({ prompt: 'ping', requestId: 'r1', sessionId: 'main' })
process.stdout.write(`${answer}\n`)
if (answer === 'unowned' || answer === 'withdrawn' || answer === 'lost') {
  const session = await client.session.create({ id: 'main', inbox: true })
  const finished = await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))
  process.stdout.write(`${finished.result?.ok?.message}\n`)
}
```

The Zig form is `client.inbox().send(.{ ... })`. Examples: [`inbox.ts`](./bindings/ts/examples/inbox.ts), [`inbox.zig`](./examples/inbox.zig), and the [Swift example](./bindings/swift/Examples/InboxSend/main.swift).

### Shared sessions

A client with `remote` keeps each session in two stores: its own, which the app reads and writes at once, and the remote one, which every device shares. `send` shows a prompt as `pending` and saves it before the network answers, also offline and across a restart. The prompt runs once. Both stores need `appendFenced`, which every built-in store has.

One process at a time runs a session: a device with providers, or the server while no device does. The `server()` plugin serves any store with `appendFenced`, such as Postgres, SQLite, or a Durable Object, through a web-standard `fetch` handler for Bun, Deno, or a Worker:

```ts
// server.ts: keep the sessions of every device, and run them while no device does.
import { Client, Store } from 'zeptos'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { Pool } from 'pg'

const client = Client.create({
  plugins: [
    server({
      // Check the app's own login here. The namespace is whose sessions the request reaches.
      authorize(request) {
        const token = request.headers.get('authorization')
        if (token !== `Bearer ${process.env.BRAIN_TOKEN}`) return undefined
        return { caller: 'ana', namespace: 'ana' }
      },
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.postgres(new Pool({ connectionString: process.env.DATABASE_URL })),
})

export default { fetch: client.server.fetch }
```

Each app names the server in `remote` and keeps its own copy in `store`. A device without providers needs no API key:

```ts
// app.ts: the same sessions on every device, each with its own copy.
import { DatabaseSync } from 'node:sqlite'
import { Client, Store } from 'zeptos'
import { relay } from 'zeptos/channels'

const access = {
  headers: { authorization: `Bearer ${process.env.BRAIN_TOKEN}` },
  url: 'https://brain.example.com',
}
const client = Client.create({
  channel: relay(access),
  providers: [],
  remote: Store.remote(access),
  store: Store.sqlite(new DatabaseSync(process.argv[2] ?? 'sessions.db')),
})

const session = await client.session.create({ id: 'main' })

const request = await session.send({ meta: { by: 'ana' }, prompt: 'ping' })
process.stdout.write(`${request.status}: ${session.pending()[0]?.prompt}\n`)
```

`session.pending()` lists the prompts the log lacks. The `connection` event reports `online` or `offline`. `client.session.list()` reads the user's sessions, and `client.follow({ scope: 'app/threads' })` syncs a log of the app's own.

`session.cancel` takes back a prompt that this device never tried to send, also offline:

```ts
import { Client, Store } from 'zeptos'

const client = Client.create({
  providers: [],
  remote: Store.remote({ url: process.argv[2] ?? 'https://brain.example.com' }),
  store: Store.memory(),
})
const session = await client.session.create({ id: 'main' })

// No server answers, so the prompt waits on this device.
const request = await session.send({ prompt: 'wrong' })
process.stdout.write(`${request.status}, ${session.pending().length} unsent\n`)

await session.cancel(request)
const ended = await session.wait(request)
process.stdout.write(`${ended.status}, ${session.pending().length} unsent\n`)
```

Examples: [`take-back.ts`](./bindings/ts/examples/take-back.ts) and [`take_back.zig`](./examples/take_back.zig).

A prompt's files go up ahead of it, a part at a time, so an upload that the network cuts goes on where it stopped. `session.file` reads a file on any device, and keeps a copy there:

```ts
// Send a file from one device, and read it on another.
import * as Fs from 'node:fs/promises'
import { Client, Store } from 'zeptos'

const remote = Store.remote({
  headers: { authorization: `Bearer ${process.env.BRAIN_TOKEN}` },
  url: 'https://brain.example.com',
})
const phone = Client.create({ providers: [], remote, store: Store.memory() })
const laptop = Client.create({ providers: [], remote, store: Store.memory() })
const session = await phone.session.create({ id: 'main' })
const other = await laptop.session.create({ id: 'main' })

// The prompt's event names each file by its digest.
const shown = new Promise<string>((resolve) => {
  other.on('events', (events) => {
    for (const event of events)
      if (event.type === 'input.accepted') resolve(event.payload.attachments![0]!.sha256)
  })
})

// The phone keeps the file with the prompt, also offline, and sends it ahead of the prompt.
const data = await Fs.readFile(process.argv[2]!, 'base64')
const attachments = [{ data, mediaType: 'image/png' }] as const
const request = await session.send({ attachments, prompt: 'What is in this file?' })

const file = await other.file({ sha256: await shown })
process.stdout.write(`${Buffer.from(file ?? '', 'base64').length} bytes\n`)
```

One prompt takes up to 22 MiB of files. Examples: [`shared-files.ts`](./bindings/ts/examples/shared-files.ts) and [`shared_files.zig`](./examples/shared_files.zig).

A program with routes of its own mounts the server beside them. Its `host` names the client and the options of each session, and hears each event:

```ts
// server.ts: serve sessions beside the program's own routes.
import { Client, Store } from 'zeptos'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

// Each project has its own key, plugins, and listeners.
const project = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
let turns = 0

const client = Client.create({
  plugins: [
    server({
      // Check the app's own login here. The server writes the author to each prompt.
      authorize: () => ({ author: 'ana', caller: 'phone' }),
      host: {
        event({ event }) {
          if (event.type === 'run.started') turns++
        },
        open: () => ({ client: project, model: 'claude-opus-5-5' }),
      },
      path: '/sync',
    }),
  ],
  providers: [],
  store: Store.memory(),
})

const app = {
  async fetch(request: Request) {
    if (new URL(request.url).pathname === '/turns') return Response.json({ turns })
    return client.server.fetch(request)
  },
}
```

`author` becomes the prompt's `meta.by`, over what the device sent. Without a `namespace`, the caller reaches the whole store. When `open` returns `undefined`, the session waits for its next message or for `client.server.run({ sessionId })`. In Zig, `Server.handle` answers one request of a connection that the program accepted. Examples: [`mount.ts`](./bindings/ts/examples/mount.ts) and [`mount.zig`](./examples/mount.zig).

Any device can switch the model of a session that another process runs, and prompt its agents. To follow an agent, a device opens the agent's session id with `inbox: false`, which streams its text and copies its log. The program names those ids, here on a route of its own:

```ts
import { loopback } from 'zeptos/transports'
import { Client, Store } from 'zeptos'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

// server.ts: run each session with agents, and list them on a route.
let agents: readonly { id: number; sessionId: string }[] = []
const brain = Client.create({
  plugins: [
    server({
      authorize: () => ({ caller: 'phone' }),
      host: {
        open: () => ({ maxDepth: 1, model: 'claude-opus-5-5', orchestration: 'direct' }),
        // An agent starts, ends and closes without an event of the session.
        rest: ({ session }) => void (agents = session.child.list()),
      },
      path: '/sync',
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.memory(),
})
const app = {
  async fetch(request: Request) {
    if (new URL(request.url).pathname !== '/agents') return brain.server.fetch(request)
    return Response.json(agents.map(({ id, sessionId }) => ({ id, sessionId })))
  },
}

// Switch the model from a device, then prompt an agent and follow its turn.
const device = Client.create({
  providers: [],
  remote: Store.remote({
    transport: loopback({ server: app }),
    url: 'https://app.example.com/sync',
  }),
  store: Store.memory(),
})
const session = await device.session.create({ id: 'main' })
await session.settings({ model: 'claude-sonnet-5-5' })

const first = await session.wait(await session.send({ prompt: 'Have a helper say hello' }))
process.stdout.write(`${first.result?.ok?.model}: ${first.result?.ok?.message}\n`)

const listed = await app.fetch(new Request('https://app.example.com/agents'))
const [helper] = (await listed.json()) as { id: number; sessionId: string }[]
const agent = await device.session.create({ id: helper!.sessionId, inbox: false })

const ended = new Promise<string>((resolve) => {
  agent.on('request', ({ requestId, result }) => {
    if (requestId === 'bye' && result?.ok) resolve(result.ok.message)
  })
})
await session.child.send({ id: helper!.id, prompt: 'Now say bye.', requestId: 'bye' })
process.stdout.write(`agent ${helper!.id}: ${await ended}\n`)
```

A session keeps the model it switched to until its host names another one. Both calls need a network, and `authorize` sees the agent or the model that each names. Examples: [`shared-agents.ts`](./bindings/ts/examples/shared-agents.ts) and [`shared_agents.zig`](./examples/shared_agents.zig).

`client.server.connect(socket)` carries every request of a device over one WebSocket, with the `socket()` transport on the device. `client.server.close({ caller })` ends a revoked caller's streams.

`send({ meta })` attaches a JSON object, such as the author, that `input.accepted` returns and the model never reads. Each model call of a shared session leaves while its journal record is still being saved, which `eagerCalls: false` turns off.

The Zig client opens such a session with `client.share`, on the store of a `Remote`. Swift has the client alone. `Server` is the Zig server, here on the same Postgres tables:

```zig
    var app: App = .{ .token = env.get("BRAIN_TOKEN") orelse return error.MissingToken };
    var postgres: zeptos.store.Postgres = try .init(gpa, io, .{
        .url = env.get("DATABASE_URL") orelse return error.MissingDatabase,
        .max_connections = 20,
        .fail = failed,
    });
    defer postgres.deinit();
    var client: zeptos.Client = try .init(gpa, io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
        .store = postgres.store(),
    });
    defer client.deinit();
    var server: zeptos.Server = try .init(&client, .{
        .authorize = .{ .ctx = &app, .call = authorize },
        .max_connections = 5000,
        // After a restart, the turns that the last process left go on.
        .namespaces = &.{"ana"},
    });
    defer server.deinit();
```

`max_connections` bounds the open connections, of which each stream holds one. `zeptos.Heap` is an allocator for such a program, with many more threads than processors. Examples: [`shared-server.ts`](./bindings/ts/examples/shared-server.ts), [`server.zig`](./examples/server.zig), [`shared.ts`](./bindings/ts/examples/shared.ts), [`shared.zig`](./examples/shared.zig), and the [Swift example](./bindings/swift/Examples/Shared/main.swift).

### Channels

A channel carries what no log keeps, such as a reply as the model writes it, or who is typing. `relay()` sends it through the server above:

```ts
// app.ts: show who is typing on every device.
import { Client, Store } from 'zeptos'
import { relay } from 'zeptos/channels'

const access = {
  headers: { authorization: `Bearer ${process.env.BRAIN_TOKEN}` },
  url: 'https://brain.example.com',
}
const channel = relay(access)
const client = Client.create({
  channel, // also carries each reply as the model writes it
  providers: [],
  remote: Store.remote(access),
  store: Store.memory(),
})

const shown = Promise.withResolvers<string>()
const stop = channel.subscribe('sessions/main/typing', (name) => shown.resolve(name))

const typing = setInterval(() => void channel.publish('sessions/main/typing', 'ana'), 500)
process.stdout.write(`${await shown.promise} is typing\n`)
```

`Channel.from` makes one from two functions, such as over Redis. Example: [`channels.ts`](./bindings/ts/examples/channels.ts).

### Model switching

`settings` sets the model for the requests that start after it. A running request keeps its model. A session with a store opens again on the model it switched to, until its `model` option changes:

```ts
// Run the second request on another model, with the whole conversation.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ model: 'claude-opus-5-5' })

const first = await session.send({ prompt: 'Run the slow check', requestId: 'first' })

// Once the first request runs a tool, switch the model and queue the second.
for await (const event of session.events(first)) if (event.type === 'tool.call') break

await session.settings({ model: 'claude-sonnet-5-5' })
const second = await session.send({ prompt: 'Then summarize it', requestId: 'second' })
```

`zeptos exec --resume ID -m MODEL` does the same. Examples: [`switch.ts`](./bindings/ts/examples/switch.ts), [`switch.zig`](./examples/switch.zig), and the [Swift example](./bindings/swift/Examples/ModelSwitch/main.swift).

### Reasoning effort

`effort` sets the reasoning effort the model spends, as Claude Code's `--effort` and Codex CLI's `model_reasoning_effort` do, for a model of any provider. The provider decides which levels a model takes, and refuses the others:

```ts
// A session whose model spends high effort.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// Opus 5.5 spends medium effort by default.
const session = await client.session.create({ effort: 'high', model: 'claude-opus-5-5' })
```

`zeptos exec --effort high` does the same. Examples: [`effort.ts`](./bindings/ts/examples/effort.ts), [`effort.zig`](./examples/effort.zig), and the [Swift example](./bindings/swift/Examples/Effort/main.swift).

### Structured output

`outputSchema` asks for answers that follow a JSON Schema, as Claude Code's `--json-schema` and Codex CLI's `--output-schema` do. The answer arrives as `output` in each request's result:

```ts
// A session whose answers follow a JSON Schema.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The model answers with a StructuredOutput call that the engine checks against the schema.
const session = await client.session.create({
  model: 'claude-opus-5-5',
  outputSchema: {
    additionalProperties: false,
    properties: { city: { type: 'string' }, population: { type: 'integer' } },
    required: ['city', 'population'],
    type: 'object',
  },
})

const request = await session.send({ prompt: process.argv[2] ?? 'Capital of France?' })
const finished = await session.wait(request)
```

`zeptos exec --output-schema schema.json` does the same and prints the output on its own line. Examples: [`structured-output.ts`](./bindings/ts/examples/structured-output.ts), [`structured_output.zig`](./examples/structured_output.zig), and the [Swift example](./bindings/swift/Examples/StructuredOutput/main.swift).

### Providers

A provider holds a vendor's base URL and credentials, so the engine never holds a token. `zeptos/providers` has a function for each of more than 300 vendors, and a bundler keeps only those an application imports. The [provider list](https://zeptos.sh/models/provider-list) names each one with the variable of its key, and says how far zeptos has checked it. `Provider.define` adds any other vendor as data:

```ts
// A vendor from the index, and one the index does not list.
import { Client, Provider } from 'zeptos'
import { groq } from 'zeptos/providers'

const acme = Provider.define({
  baseUrl: 'https://api.acme.example/v1',
  id: 'acme',
  models: { 'acme-large': { contextWindow: 200_000 } },
})

const client = Client.create({
  providers: [
    groq({ apiKey: process.env.GROQ_API_KEY }),
    acme({ apiKey: process.env.ACME_API_KEY }),
  ],
})
const session = await client.session.create({ model: 'openai/gpt-oss-120b', provider: 'groq' })
```

The model picks its protocol, and the protocol picks the harness: Messages runs `claude`, Claude Code's prompt and tools, Responses runs `codex`, Codex CLI's, and Chat Completions runs `generic`, Codex CLI's prompt and tools for any other model. A session's `harness` option overrides the choice where the vendor serves that harness's protocol: `harness: 'codex'` runs `deepseek-flash` or `deepseek-v4-pro` over DeepSeek's Responses API, and `harness: 'gemini'` on `google()` runs zeptos's own prompt and shell tool over Google's Interactions API. A session compacts at the context window the vendor lists for the model. A `generic` session sends a model the reasoning it wrote, and never sends it to another model or provider.

The command line reads the key from the vendor's variable, or from the file `zeptos login` saved for that vendor. `zeptos login openai --key` and `zeptos login anthropic --key` save a key, since those names alone sign in to a subscription. A turn prints one line on stderr when nobody has completed one there with zeptos:

```sh
# Each provider's id, how far zeptos has checked it, and the variable of its key
zeptos providers

# Save Groq's key in ~/.zeptos/keys/groq, read from one line of stdin, and run a request on it
zeptos login groq
zeptos exec --provider groq -m openai/gpt-oss-120b 'Fix the failing test'

# Run Gemini over Interactions with the key in GEMINI_API_KEY
zeptos exec --harness gemini -m gemini-3.8-flash 'Fix the failing test'
```

`~/.zeptos/providers.json` adds providers to the command line, by id, each with the fields of `Provider.define`. `ACME_API_KEY` or `zeptos login acme` holds this one's key:

```json
{
  "acme": {
    "baseUrl": "https://api.acme.example/v1",
    "keyEnv": ["ACME_API_KEY"],
    "models": { "acme-large": { "contextWindow": 200000 } }
  }
}
```

Examples: [`vendors.ts`](./bindings/ts/examples/vendors.ts), [`vendors.zig`](./examples/vendors.zig), and the [Swift example](./bindings/swift/Examples/Vendors/main.swift).

#### Costs

A finished request's usage holds what it cost in dollars, at the vendor's list price for each of its model calls, summaries and cached tokens included. It is left out when the price is unknown, and on a subscription. The index holds the prices of [models.dev](https://models.dev), and `models: { 'acme-large': { price: '4/20/0.2/5' } }` sets one: input, output, cache reads and cache writes, for a million tokens.

```ts
// Print what a request cost.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create({ model: 'claude-opus-5-5' })

const finished = await session.wait(await session.send({ prompt: 'ping' }))
if (finished.result?.ok) {
  const { message, usage } = finished.result.ok
  process.stdout.write(`${message}\n$${usage.costUsd}\n`)
}
```

Examples: [`cost.ts`](./bindings/ts/examples/cost.ts), [`cost.zig`](./examples/cost.zig), and the [Swift example](./bindings/swift/Examples/Cost/main.swift).

#### Custom endpoints

`anthropic()`, `openai()`, `openaiCompatible()`, and `ollama()` take options of their own. A session that names no harness runs `claude` on `anthropic()`, `codex` on `openai()`, and `generic` on the other two. `xai()` runs `grok`, zeptos's own harness on xAI's Responses API, which keeps the model's reasoning across tool calls. No live turn has checked it yet, and a session that names `generic` stays on Chat Completions. The `plain` harness sends only a `system` prompt. `Provider.from` sets each part of a provider, and `http({ fetch })` sends requests through another `fetch`:

```ts
// Six providers on one client, and a session on any of them.
import { Client, Provider } from 'zeptos'
import { anthropic, google, ollama, openai, openaiCompatible, xai } from 'zeptos/providers'
import { http } from 'zeptos/transports'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
    google({ apiKey: process.env.GEMINI_API_KEY }),
    // Any server that speaks Chat Completions, such as vLLM or llama.cpp.
    openaiCompatible({ baseUrl: 'http://localhost:8080/v1' }),
    ollama(),
    xai({ apiKey: process.env.XAI_API_KEY }),
    // A gateway in front of Anthropic, with its own credential.
    Provider.from({
      baseUrl: 'https://gateway.example',
      headers: () => ({ 'x-api-key': process.env.GATEWAY_API_KEY ?? '' }),
      id: 'gateway',
      transport: http(),
    }),
  ],
})
```

Examples: [`providers.ts`](./bindings/ts/examples/providers.ts), [`providers.zig`](./examples/providers.zig), and the [Swift example](./bindings/swift/Examples/Providers/main.swift).

### Transports

A provider sends its requests through its transport, `http()` by default. A host-written transport receives each request the engine wrote, with the base URL and credential added, and returns the response with a streamed body, so the host can answer requests itself:

```ts
// A transport that prints each request, then sends it on with `fetch`.
import { Client, Transport } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const transport = Transport.from({
  request(request) {
    process.stdout.write(`transport: ${request.method} ${new URL(request.url).pathname}\n`)
    return fetch(request.url, {
      body: request.body,
      headers: request.headers,
      method: request.method,
      redirect: 'manual',
      signal: request.signal,
    })
  },
  type: 'http',
})

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY, transport })],
})
```

A Zig provider takes `.transport` in place of `std.http`. Examples: [`transport.ts`](./bindings/ts/examples/transport.ts) and [`transport.zig`](./examples/transport.zig).

### Subscription plans

With `plan`, `anthropic()` and `openai()` send requests on a Claude or ChatGPT subscription, shaped as Claude Code and Codex CLI send them. The `login()` plugin puts the login `zeptos login` saves on the client, and refreshes its token:

```ts
// Sign in to a Claude subscription once, then send each request on the saved login.
import { Client } from 'zeptos'
import { login } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const claude = login({ issuer: 'claude' })
const client = Client.create({ plugins: [claude], providers: [anthropic({ plan: claude.plan })] })

if (!(await client.login.read()))
  await client.login.signIn({ open: (url) => void process.stderr.write(`Visit ${url}\n`) })

const session = await client.session.create()
```

In Zig, `plan` names the directory of a saved login. In Swift, `login()` returns the plugin with `plan` for `anthropic` and `credentials` for `openai`. Examples: [`plan.ts`](./bindings/ts/examples/plan.ts), [`plan.zig`](./examples/plan.zig), and the [Swift example](./bindings/swift/Examples/Plan/main.swift).

### Claude Code

`claudeCode()` runs each turn in the installed, signed-in `claude` over stream-json, on the login Claude Code holds. Claude Code's own tools are off: it offers the session's tools as `mcp__zeptos__NAME`, and each call it asks for runs in the session, which can cancel it. `claudeCode.probe()` reports whether `claude` is installed and signed in without a model call:

```ts
// Run each turn in the installed `claude`, on its login.
import { Client } from 'zeptos'
import { claudeCode } from 'zeptos/providers'

const gateway = process.env.ZEPTOS_ANTHROPIC_BASE_URL
const options: claudeCode.Options = {
  env: gateway ? { ANTHROPIC_API_KEY: 'test', ANTHROPIC_BASE_URL: gateway } : undefined,
  path: process.env.ZEPTOS_CLAUDE_CODE ?? 'claude',
}

// Whether `claude` is installed and signed in, without a model call.
const status = await claudeCode.probe(options)
if (status.state !== 'ready') {
  process.stderr.write(
    `claude-code: ${status.state}${status.message ? `: ${status.message}` : ''}\n`,
  )
  process.exit(1)
}

const client = Client.create({ providers: [claudeCode(options)] })
// Direct tools: each call reaches Claude Code as `mcp__zeptos__NAME`.
const session = await client.session.create({ orchestration: 'direct' })
```

It needs Claude Code 2.1.302 or later, and Node in TypeScript. In Zig, `providers.claudeCode(.{ .host = &claude })` takes a `ClaudeCode` that owns the processes, and `claude_code.probe` probes. Examples: [`claude-code.ts`](./bindings/ts/examples/claude-code.ts) and [`claude_code.zig`](./examples/claude_code.zig).

### Events

`session.events(request)` yields one request's events from the store, then each new one, and ends after `run.completed` or `run.failed`. The types are `input.accepted`, `input.blocked`, `run.started`, `assistant.delta`, `assistant.message`, `model.attempt.retrying`, `tool.call`, `tool.result`, `run.completed`, and `run.failed`. Each has `at`, the Unix time in milliseconds at which the session published it. The store keeps each in the wire format, and `Event.fromWire` converts one.

```ts
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.memory(),
})
const session = await client.session.create({ id: 'main' })
await session.wait(await session.send({ prompt: 'ping' }))

// The store keeps the time of each event, so a later process reads the same ones.
const { events } = await Store.history(client.store, { sessionId: 'main' })
const [first, last] = [events[0]?.at, events.at(-1)?.at]
if (first === undefined || last === undefined) throw new Error('An event has no time.')
process.stdout.write(`answered in under ${Math.floor((last - first) / 1000) + 1} s\n`)
```

Examples: [`event-times.ts`](./bindings/ts/examples/event-times.ts) and [`event_times.zig`](./examples/event_times.zig).

A listener that throws stops neither the session nor the other listeners: the session emits `error` with the throw and the event's name.

### Trajectories

The `trajectory()` plugin folds a session into the [Harbor](https://harborframework.com) ATIF trajectory that `zeptos exec --trajectory` writes, with each agent embedded:

```ts
// A session as one Harbor ATIF trajectory.
import { Client } from 'zeptos'
import { trajectory } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [trajectory()],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The trajectory shows each direct tool call, so Code Mode is off.
const session = await client.session.create({ id: 'main', orchestration: 'direct' })

await session.wait(await session.send({ prompt: 'Run both checks' }))

const document = await session.trajectory.get({ version: '1.0.0' })
```

In Zig, `plugins.trajectory()` adds `session.trajectory()`, whose `write` prints the document. In Swift, `session.actions("trajectory", as: Trajectory.Actions.self)` returns it as `JSON`. Examples: [`trajectory.ts`](./bindings/ts/examples/trajectory.ts), [`trajectory.zig`](./examples/trajectory.zig), and the [Swift example](./bindings/swift/Examples/SessionTrajectory/main.swift).

### Streaming

With the `stream()` plugin, `assistant.delta` and, with `toolInput`, `tool.input.delta` reach `live` listeners, and the log keeps only finished messages and calls:

```ts
// Print each piece of text and tool input as the model writes it.
import { Client } from 'zeptos'
import { stream, tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      effect: 'none',
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: () => 'Sunny, 21 °C',
    }),
    stream({ toolInput: true }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

// Live pieces print as they arrive. The log keeps the rest.
session.on('live', (events) => {
  for (const event of events)
    if (event.type === 'tool.input.delta') process.stdout.write(`input: ${event.payload.text}\n`)
    else if (event.type === 'assistant.delta') process.stdout.write(`text: ${event.payload.text}\n`)
})

const request = await session.send({ prompt: 'What is the weather in Paris?' })
await session.wait(request)
```

Examples: [`stream.ts`](./bindings/ts/examples/stream.ts), [`stream.zig`](./examples/stream.zig), and the [Swift example](./bindings/swift/Examples/Streaming/main.swift).

### Code Mode

On the claude and codex harnesses, the model calls tools from JavaScript cells through `exec` and `wait`. The brain runs [Zembed](https://github.com/wevm/zembed) in TypeScript, Zig, Swift, and `zeptos`. A client from `zeptos` has the `codeMode()` and `sandbox()` plugins by default. A persistent session keeps `store()` values per named hand across turns and restarts. Each call a cell makes sends its own events, which `nestedEvents: false` turns off. `orchestration: 'direct'` turns Code Mode off:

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

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })

// A cell is one `exec` call. Each call it makes sends events too, with the `exec` call's id as
// `parentCallId`.
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(await session.send({ prompt: 'What is the weather in Paris?' }))
```

Examples: [`code-mode.ts`](./bindings/ts/examples/code-mode.ts), [`code_mode.zig`](./examples/code_mode.zig), and the [Swift example](./bindings/swift/Examples/CodeModeCells/main.swift).

### Sandbox

Each session has its own sandbox, with files under `/workspace`, a shell, and Python: `tools.fs`, `tools.sh`, and `tools.py`. Without a workspace, Code Mode's `exec` description declares them with Zembed's `sandbox.declarations()`. `sandbox({ memoryBytes, interruptChecks })` sets its limits. A command the sandbox cannot run, such as `perl build.pl`, goes to the workspace or a hand over a scratch copy of those files. Its changes land back all or none, and a file the cell changed since keeps the cell's edit:

```ts
// A codex session whose cell builds a file in its sandbox with the workspace's perl.
import { Client } from 'zeptos'
import { openai } from 'zeptos/providers'

const client = Client.create({
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })

// The cell's delegated command is a nested call of its `exec`, not an event of its own.
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(
  await session.send({ prompt: 'Build out.txt from in.txt with build.pl.' }),
)
```

Examples: [`sandbox.ts`](./bindings/ts/examples/sandbox.ts) and [`sandbox.zig`](./examples/sandbox.zig).

### Sandbox files

`sandbox({ files })` starts each session's sandbox with files under `/workspace`, as text or bytes. Cells read and edit them with `tools.fs`, `tools.sh`, and `tools.py`, and an edit stays in that session's sandbox. A checkpoint restores only with the same files:

```ts
// A codex session whose sandbox starts with the song's files.
import { Client } from 'zeptos/lite'
import { codeMode, sandbox } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    codeMode(),
    // Each path sits under `/workspace`, and a string is the file's UTF-8 text.
    sandbox({
      files: { '/workspace/parts/bass.txt': 'x..x\n', '/workspace/song.txt': 'Dm9 Bbmaj7' },
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
```

Examples: [`sandbox-files.ts`](./bindings/ts/examples/sandbox-files.ts) and [`sandbox_files.zig`](./examples/sandbox_files.zig).

### Sandbox images

`sandbox({ image })` gives every cell the globals of Zembed's `Image.build`, such as a game's `room` whose methods call the host's actions. Its setup scripts run once, and each cell starts from the result. A checkpoint restores only with the same image bytes, so pair a new image with a new `resourceId`:

```ts
// A codex session whose cells start with the game's `room` from a sandbox image.
import { Client } from 'zeptos/lite'
import { codeMode, sandbox, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { Image } from 'zembed'
import { z } from 'zod'

// Setup runs once, and each cell restores its globals, which call the host's actions.
const image = await Image.build({
  scripts: ['globalThis.room = { track: (player, name) => tools.music.track({ player, name }) }'],
})

const client = Client.create({
  plugins: [
    codeMode(),
    sandbox({ image }),
    tool({
      actions: {
        track: {
          description: "Returns a player's track pattern.",
          input: z.object({ name: z.string(), player: z.string() }),
          run: (input) => {
            process.stdout.write(`track ${input.player} ${input.name}\n`)
            return 'x...x...'
          },
        },
      },
      name: 'music',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  harness: 'codex',
  model: 'custom-gpt',
  system: 'You make music with the player.',
})
```

Examples: [`image.ts`](./bindings/ts/examples/image.ts) and [`image.zig`](./examples/image.zig).

### Custom agents

`system` replaces the harness's prompt on every harness, and a session without a workspace offers none of the harness's own tools and describes no machine. With the `codeMode()` plugin, such a session still runs Code Mode, and its cells call only the host's tools and the sandbox:

```ts
// A music agent whose only tool sets the song's tempo, called from a JavaScript cell.
import { Client } from 'zeptos/lite'
import { codeMode, tool, voice } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'
import { gptLive } from 'zeptos/voices'

// `zeptos/lite` adds no workspace, so the model sees only the host's tools.
const client = Client.create({
  plugins: [
    codeMode(),
    tool({
      description: "Sets the song's tempo.",
      input: z.object({ bpm: z.number() }),
      name: 'set_tempo',
      // A real host would change the song.
      run: (input) => {
        process.stdout.write(`set_tempo ${input.bpm}\n`)
        return 'The tempo is now 124 BPM.'
      },
    }),
    // Each voice talks to the player, in place of zeptos's coding-agent instructions.
    voice({
      instructions: 'You talk to a player about their song. Delegate every change to the song.',
      provider: gptLive(),
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

// The host's system prompt replaces Codex CLI's coding prompt.
const session = await client.session.create({
  harness: 'codex',
  model: 'custom-gpt',
  system: "You compose music for a game. Call the host's tools to change the song.",
})

session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})
```

`instructions` on `voice()` or `session.voice.create` replaces the voice model's instructions in the same way, and Gemini keeps zeptos's sentences about its `delegate` function after them. Examples: [`custom-agent.ts`](./bindings/ts/examples/custom-agent.ts) and [`custom_agent.zig`](./examples/custom_agent.zig).

### Tool actions

`tool()` with `actions` gives the model one namespace of the host's functions, such as a game's music interface. A cell calls each as `tools.music.track(input)`, and a direct call names it `music__track`. Each action's Zod or other Standard Schema becomes its JSON Schema, and each call validates against it before `run`:

```ts
// A codex session that makes music through the game's actions, from a JavaScript cell.
import { Client } from 'zeptos/lite'
import { codeMode, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

// `zeptos/lite` adds no workspace, so a cell reaches only the game's actions.
const client = Client.create({
  plugins: [
    codeMode(),
    tool({
      actions: {
        track: {
          description: "Returns a player's track pattern.",
          input: z.object({ name: z.string(), player: z.string() }),
          run: (input) => {
            process.stdout.write(`track ${input.player} ${input.name}\n`)
            return 'x...x...'
          },
        },
      },
      name: 'music',
    }),
    tool({
      actions: {
        sidechain: {
          description: 'Ducks the bass under another track.',
          input: z.object({ amount: z.number().min(0).max(1), source: z.string() }),
          run: (input, context) => {
            // A room can commit the edit and its receipt under this key in one transaction.
            if (!context.operationId) throw new Error('This edit requires a cell.')
            process.stdout.write(`sidechain ${input.source} ${input.amount}\n`)
            return 'ducked'
          },
        },
      },
      name: 'mixer',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  harness: 'codex',
  model: 'custom-gpt',
  resourceId: 'room/42/v1',
  system: 'You make music with the player.',
})
```

`resourceId` identifies the room and its API version across restarts. A change blocks an interrupted turn and separates the values cells store. Use a separate session for each player and room, since the conversation stays with the session. Examples: [`music.ts`](./bindings/ts/examples/music.ts) and [`music.zig`](./examples/music.zig).

Finish pending requests before adding `resourceId` to an existing session. An interrupted turn also needs its original hand workspace and tool definitions. If two hands report the same path on different machines, use distinct resource IDs.

With a lease, pass `context.fence` to `store.appendFenced` to reject edits after takeover. For external writes, check ownership and the room revision in the transaction that commits the edit and receipt. Direct calls omit `operationId`. A fresh model call can ask for the same edit under another id.

On Cloudflare Workers, `sandbox({ module })` takes Zembed's `zembed-core-py.wasm`, which carries the shell and Python, as a module import. A Worker without it runs direct calls, and a client's `codeMode()` refuses. `Store.durableObject(ctx.storage)` splits large entries in one transaction. Like `Store.sqlite`, it reads from the last checkpoint and loads past results on demand unless an event spans multiple rows.

### Retries

The engine sends a failed model call again after a backoff when the error is transient, such as HTTP 429, 500, or a cut stream. `model.attempt.retrying` announces it. Without a network the call waits for one, up to an hour, and those tries do not count as attempts. Deadlines bound each attempt, tool call, and permit, and `limits.modelCalls` bounds a turn:

```ts
// Print each retry of a failed model call.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  // How long an attempt, a tool call, and a permit may take before they fail.
  deadlines: { attemptMs: 1_800_000, permitMs: 1_800_000, toolMs: 900_000 },
  // The most model calls one turn sends before it fails with the `model_calls` code.
  limits: { modelCalls: 500 },
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  // A fixed seed repeats each retry's jitter, for a test. Without one each session draws one.
  retrySeed: process.env.ZEPTOS_RETRY_SEED ? Number(process.env.ZEPTOS_RETRY_SEED) : undefined,
})

const session = await client.session.create()

const request = await session.send({ prompt: 'ping' })
for await (const event of session.events(request))
  if (event.type === 'model.attempt.retrying') {
    const retry = event.payload
    const ms = retry.delayNs / 1_000_000
    process.stdout.write(
      `${retry.errorClass}: attempt ${retry.nextAttempt} of ${retry.maxAttempts} in ${ms} ms\n`,
    )
  }
```

Examples: [`retries.ts`](./bindings/ts/examples/retries.ts), [`retries.zig`](./examples/retries.zig), and the [Swift example](./bindings/swift/Examples/Retries/main.swift).

### Local models

`zeptos-sim forward` sends each model call to a local server such as Ollama, so a session costs nothing. Exchanges posted to `/zeptos-sim/queue` answer the next calls first, which scripts a reply or a fault into a run ([`tools/mock/README.md`](./tools/mock/README.md)):

```ts
// A session on a local model through zeptos-sim, which forwards each model call to Ollama.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

// The forwarder runs first:
// `zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --port 7373`.
const client = Client.create({ providers: [anthropic({ baseUrl: 'http://localhost:7373' })] })

const session = await client.session.create()
```

Examples: [`local.ts`](./bindings/ts/examples/local.ts), [`local.zig`](./examples/local.zig), and the [Swift example](./bindings/swift/Examples/LocalModel/main.swift).

### Plugins

A plugin adds a typed namespace to each session with `actions`, to the client with `clientActions`, and tools or a workspace to the agent with `config`. The built-in plugins use the same shape:

```ts
// A plugin with a namespace on the client and on each session.
import { Client, Plugin } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const notes = Plugin.from({
  actions: (context) => ({ title: () => `Session ${context.session.id}` }),
  clientActions: (context) => ({ open: () => context.client.sessions.size }),
  id: 'notes',
})

const client = Client.create({
  plugins: [notes],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ id: 'main' })

process.stdout.write(`${session.notes.title()}, ${client.notes.open()} open\n`)
```

Two plugins cannot share an `id`, and an `id` cannot name a built-in member. Zig plugins add no namespaces, so `Client` and `Session` methods take their place, and a plugin's own state sits behind its `run` context. Examples: [`plugin.ts`](./bindings/ts/examples/plugin.ts), [`plugin.zig`](./examples/plugin.zig), and the [Swift example](./bindings/swift/Examples/NotesPlugin/main.swift).

### Host tools and permissions

The `tool()` plugin offers the model a tool the host runs. With `permissionMode: 'ask'`, `permit` runs before each call of a tool whose `effect` is not `none`. It returns nothing to allow the call, or the reason to deny it:

```ts
// A host tool the model may call, and a permit that allows only it.
import { Client } from 'zeptos/lite'
import { tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

// `zeptos/lite` adds no default workspace, so the harness offers none of its own tools.
const client = Client.create({
  permissionMode: 'ask',
  permit: (call) => (call.name === 'weather' ? undefined : 'Only the weather tool is allowed.'),
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      effect: 'external', // asks for a permit in ask mode, where 'none' never does
      input: z.object({ city: z.string() }),
      name: 'weather',
      // A real host would look the city up.
      run: () => 'Sunny, 21 °C',
      waits: true, // the call lasts until `run` ends, past any deadline
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()
```

Each call receives a `signal`, which aborts when the host cancels the request. A tool with `waits: true` suits work of any length, such as a clone. No deadline ends its call, and a Code Mode script that awaits it does not yield. Examples: [`tools.ts`](./bindings/ts/examples/tools.ts), [`tools.zig`](./examples/tools.zig), and the [Swift example](./bindings/swift/Examples/HostTools/main.swift).

### Hooks

`client.on` adds a listener that the client asks at five points of a turn, on every harness: `session.start`, `prompt.submit`, `tool.call`, `tool.result`, and `turn.end`. A listener returns what should change, or nothing. `event.tool` is the harness's name for the tool, and `event.command` holds a shell command on every harness:

```ts
// A listener that adds context before a tool call, and one that replaces the result.
import { Client } from 'zeptos/lite'
import { tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      input: z.object({ city: z.string() }),
      name: 'weather',
      run: () => 'Sunny, 21 °C',
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

client.on('tool.call', (event) => {
  // A guard returns `{ deny: 'why' }`, and nothing leaves the call as it is.
  if (event.tool !== 'weather') return
  process.stdout.write(`tool.call: ${event.tool} ${JSON.stringify(event.input)}\n`)
  return { context: 'Give temperatures in Celsius.' }
})
client.on('tool.result', (event) => {
  if (event.tool === 'weather') return { result: 'Sunny, 21 °C, checked by a hook' }
})
```

| Event | Asked | May return |
| --- | --- | --- |
| `session.start` | Before the first prompt after a session opens | `context` |
| `prompt.submit` | Before a model reads a prompt, also one sent with `steer` or by an agent | `context`, or `deny` to block the prompt |
| `tool.call` | Before each tool call, also one in a Code Mode cell | `context`, `input`, `decision`, or `deny` to stop the call |
| `tool.result` | After each tool call that succeeded | `context`, or `result` to replace the result |
| `turn.end` | When the model would end its turn | `continue`, a reason to go on, up to eight times a turn |

Listeners run in order, and each reads the input that the ones before it changed. A `tool.call` listener that throws or misses `deadlines.hookMs` denies its call. Any other failure adds nothing, and `client.on('error')` reports both. The tool calls of agents reach the listeners too, with an `agentId`.

After a crash, a listener whose answer was not stored is asked again, so its effects must be safe to repeat. Examples: [`hooks.ts`](./bindings/ts/examples/hooks.ts), [`hooks.zig`](./examples/hooks.zig), and the [Swift example](./bindings/swift/Examples/ToolHooks/main.swift).

### MCP servers

The `mcp()` plugin opens MCP servers for each session, over stdio or Streamable HTTP, and offers their tools as `mcp__<server>__<tool>`. Each harness frames the results as Claude Code or Codex CLI does:

```ts
// An MCP server the session starts, whose tools the model calls
import { Client } from 'zeptos'
import { mcp } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const [prompt = 'Echo hi', command = 'npx', ...args] = process.argv.slice(2)

// The server starts when the session opens, and stops when it closes.
const client = Client.create({
  plugins: [mcp({ servers: [{ args, command, name: 'everything' }] })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ orchestration: 'direct' })
```

`zeptos exec --mcp-config servers.json` reads Claude Code's `mcpServers` config. Examples: [`mcp.ts`](./bindings/ts/examples/mcp.ts), [`mcp.zig`](./examples/mcp.zig), and the [Swift example](./bindings/swift/Examples/McpServers/main.swift).

### Workspaces

The `workspace()` plugin runs the harness's Read, Write, Edit, and Bash tools in a directory, through `zeptos-workspace.wasm`, the Zig code `zeptos` runs. A client from `zeptos` has one in the current directory by default, and `defaults: []` removes it. Read also returns PNG, JPEG, GIF and WebP images of up to 2,000 pixels a side, PDFs of up to 10 pages, and Jupyter notebooks with their outputs. Bash starts commands in the background, and the model reads a notice when one ends:

```ts
// The model starts a command in the background, and each tool result and message prints.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

// The default plugins give each session a workspace in the current directory.
const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The model starts the background job with a direct Bash call, so Code Mode is off.
const session = await client.session.create({ orchestration: 'direct' })

const request = await session.send({ prompt: 'Run the slow check in the background' })
for await (const event of session.events(request)) {
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
  if (event.type === 'assistant.message') process.stdout.write(`${event.payload.text}\n`)
}
```

Examples: [`background.ts`](./bindings/ts/examples/background.ts), [`background.zig`](./examples/background.zig), the [Swift example](./bindings/swift/Examples/Background/main.swift), and [`basic.zig`](./examples/basic.zig) and the Swift [`Basic`](./bindings/swift/Examples/Basic/main.swift) for a whole agent.

### Rules and skills

`zeptos exec` and `zeptos serve` read the `AGENTS.md`, `CLAUDE.md`, and `SKILL.md` files of the user, of the current directory, and of the directories above it. Each harness finds them and sends them as its own client does, Claude Code or Codex CLI. `--no-rules` leaves them out. A client reads them with `rules`:

```ts
// A session that reads the rules and skills of a repository and its user.
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [workspace({ root: process.argv[3] ?? '.', rules: true, sharedSkills: true })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
```

The model reads a skill's file when a task needs it. Claude Code and Codex CLI look for skills in different directories. With `sharedSkills`, every model gets one list of the skills in `.agents`, `.claude`, and `.codex`, with their descriptions. Examples: [`rules.ts`](./bindings/ts/examples/rules.ts), [`rules.zig`](./examples/rules.zig), and the [Swift example](./bindings/swift/Examples/Rules/main.swift).

### Parallel tools

Tool calls that only read, such as `Read` and a plugin's tools with `effect: 'none'`, run beside each other when a reply asks for several in a row. With `parallelTools`, every call of a reply does, commands and edits included. Their results reach the model in call order:

```ts
// Run the tool calls of one reply beside each other.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  parallelTools: true,
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// `parallelTools` runs a reply's direct calls together, so the session opts out of Code Mode.
const session = await client.session.create({ orchestration: 'direct' })
```

`zeptos exec --parallel-tools` does the same. Examples: [`parallel.ts`](./bindings/ts/examples/parallel.ts), [`parallel.zig`](./examples/parallel.zig), and the [Swift example](./bindings/swift/Examples/Parallel/main.swift).

### Compaction

A session summarizes its history before a model call once it nears the context window, and `compact` does it on demand between requests. Each harness summarizes as its oracle does, and a request refused as too large compacts and goes again once:

```ts
// A smaller context window, and a summary on demand.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  // Compaction is due at the window less 33,000 tokens.
  compaction: { windowTokens: 200_000 },
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'Say hello' })

process.stdout.write(`while running: ${await session.compact()}\n`)
```

Examples: [`compact.ts`](./bindings/ts/examples/compact.ts), [`compact.zig`](./examples/compact.zig), and the [Swift example](./bindings/swift/Examples/Compact/main.swift).

### Agent tree

With `maxDepth` above 0, the model starts agents, each a session of its own. A child's completion starts its parent's next turn, and the tree resumes with the session. An agent that the model starts runs its parent's harness and provider, and a plain agent gets only the agent tools:

```ts
// The model may start agents one level deep, each a session of its own.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.send({ prompt: 'Have a helper say hello' })

// `settle` resolves once no agent runs, so each completion's request has ended.
await session.settle()

for (const child of session.child.list()) {
  if (child.status === 'completed') await session.child.retain(child)
  process.stdout.write(`agent ${child.id} (${child.mode}, depth ${child.depth}): ${child.status}\n`)
}
```

`agentLabels` lists the labels that the model may give an agent it starts, and `child.label` returns the one it chose, so a host can tell kinds of agents apart ([`labels.ts`](./bindings/ts/examples/labels.ts), [`labels.zig`](./examples/labels.zig), [`Labels`](./bindings/swift/Examples/Labels/main.swift)).

An agent can also call the plugins' tools, and `sessionId` then names the agent. In Zig, agents run on threads of their own, so each tool opts in with `agents = true`.

`relativeAddressing` lets an agent message `"parent"` and list agents by kinship, `maxDrives` caps the number of agents that run at once, and `session.child.send` sends one agent a prompt. `zeptos exec --max-depth N` runs the same tree. Examples: [`agents.ts`](./bindings/ts/examples/agents.ts), [`relatives.ts`](./bindings/ts/examples/relatives.ts), [`drives.ts`](./bindings/ts/examples/drives.ts), [`messages.ts`](./bindings/ts/examples/messages.ts), their `.zig` twins in [`examples/`](./examples), and the Swift [`Agents`](./bindings/swift/Examples/Agents/main.swift), [`Relatives`](./bindings/swift/Examples/Relatives/main.swift), [`Drives`](./bindings/swift/Examples/Drives/main.swift), and [`Messages`](./bindings/swift/Examples/Messages/main.swift).

### Agents on other providers

`provider` starts an agent on any provider of the client, with that provider's key and the harness it names for `model`. The two agents exchange only prompts and results, and a restart brings each back on its own provider:

```ts
// A Claude session whose agent runs on GPT, with that provider's own key.
import { Client } from 'zeptos'
import { anthropic, openai } from 'zeptos/providers'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
  ],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.child.create({ model: 'gpt-6.1-sol', prompt: 'Say hello.', provider: 'openai' })

// The agent's result starts a request of the session, which answers it.
await session.settle()

for (const { harness, id, model, provider } of session.child.list())
  process.stdout.write(`agent ${id}: ${model} from ${provider} on ${harness}\n`)
```

The model picks a provider too. `spawn_agent` lists each provider of the client with its models, so an agent can spend on any key the client holds:

```ts
// Claude may start agents on each provider of the client, here GPT.
import { Client } from 'zeptos'
import { anthropic, openai } from 'zeptos/providers'

const client = Client.create({
  providers: [
    anthropic({ apiKey: process.env.ANTHROPIC_API_KEY }),
    openai({ apiKey: process.env.OPENAI_API_KEY }),
  ],
})

const session = await client.session.create({ maxDepth: 1 })

session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

// The model reads the providers and their models from its `spawn_agent` tool.
await session.send({ prompt: 'Have GPT say hello' })
await session.settle()

for (const { harness, id, model, provider } of session.child.list())
  process.stdout.write(`agent ${id}: ${model} from ${provider} on ${harness}\n`)
```

An agent keeps its provider for life, and the agents it starts inherit it unless they name another. If a client no longer has the provider, only that agent fails. Examples: [`lead-providers.ts`](./bindings/ts/examples/lead-providers.ts), [`lead_providers.zig`](./examples/lead_providers.zig), its [Swift twin](./bindings/swift/Examples/LeadProviders/main.swift), [`mixed-agents.ts`](./bindings/ts/examples/mixed-agents.ts), [`mixed_agents.zig`](./examples/mixed_agents.zig), and the [Swift example](./bindings/swift/Examples/MixedAgents/main.swift).

### Child sessions

`child.create` starts a background child with a `prompt` under `parentId` (default 0). Set `mode: 'foreground'` to open a conversation, optionally without a prompt. `child.retain` brings a background child to the foreground without changing its ID or pending completion.

Claude can call `spawn_agent({ mode: 'foreground' })` directly or through Code Mode. The receipt contains `agent_id`, `session_id`, `mode` and `status`. `send_agent_message({ agent_id, prompt, completion: 'parent' })` starts another turn on a direct child. Its receipt says whether the result comes to the caller. Use `message` instead of `prompt` to coordinate across the tree.

An initial prompt reports to the parent in either mode. Later sends default to the host alone. Pass `completion: ['parent', peer.id]` to notify both once, or `'host'` to start no other turn. Routes accept up to 16 entries within one tree. Routing does not restrict access.

Idle host-created children release their places under `maxAgents`. Direct prompts compete with new tasks for those places. `child.list({ after, limit })` starts after the last node ID. Set `limit` to 1–500 or omit it for all matches.

`Store.history` reads committed events by `sessionId` without opening a session or taking its lease. Subscribe to `history` before paging, then read from `next` through each notice's `through`. Both count committed rows from zero. A `partial` page lacks earlier events.

Supply a stable `requestId` and the same options to retry `child.create` or `child.send`. `child.get`, `child.wait` and `child.cancel` address one request. A steer joins the assigned turn. Examples: [TypeScript](./bindings/ts/examples/messages.ts), [Zig](./examples/messages.zig) and [Swift](./bindings/swift/Examples/Messages/main.swift).

```ts
// Follow the delegated task with a question for the same agent.
import { Client, Store } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [workspace({ root: '.' })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
const session = await client.session.create({ maxDepth: 1 })
session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

const child = await session.child.create({
  prompt: process.argv[2] ?? 'Say hello.',
  requestId: 'greeting',
})
await session.settle()

const page = await session.child.history({ id: child.id, limit: 1 })
process.stdout.write(`first request: ${page.events[0]?.requestId}\n`)
const target = { id: child.id, requestId: 'farewell' }
await session.child.send({ ...target, prompt: 'Now say bye.' })
const answer = await session.child.wait(target)
if (answer.result?.ok) {
  process.stdout.write(`agent ${target.id}: ${answer.result.ok.message}\n`)

  // Node numbers repeat across trees. The host authorizes one pair of session IDs.
  const other = await client.session.create({ maxDepth: 1 })
  const receiver = await other.child.create({
    mode: 'foreground',
  })
  const notice = { id: receiver.id, requestId: 'farewell-notice' }
  async function relay(sourceId: string, destinationId: string) {
    if (sourceId !== child.sessionId || destinationId !== receiver.sessionId) return
    // Send host-selected text, never the source transcript or its tools.
    await other.child.send({ ...notice, prompt: 'The greeter finished its farewell.' })
  }

  await relay(session.id, receiver.sessionId)
  await relay(child.sessionId, other.id)
  if (await other.child.get(notice)) throw new Error('A denied notice reached the receiver.')
  process.stdout.write('denied: no request\n')

  await relay(child.sessionId, receiver.sessionId)
  const receipt = await other.child.wait(notice)
  if (receipt.result?.ok) process.stdout.write(`receiver: ${receipt.result.ok.message}\n`)
}

await client.dispose()

// Continue from the cursor without opening another session.
await Store.history(client.store, { after: page.next, sessionId: child.sessionId })
```

Built-in stores check the current inbox owner in the same transaction as each leased write. Custom stores need `appendFenced` for this guarantee. A takeover cannot undo a tool call that already started.

The tree index keeps one position per node. Recovery reads each identity once instead of every revision. A missing or stale index falls back to the full log.

### Voice

The `voice()` plugin puts a voice in front of a session. The voice names its own vendor from `zeptos/voices`, apart from the agent's providers, `live.connect` creates its realtime session, and each request the user speaks goes to the agent:

```ts
// A GPT-Live voice in front of a session.
import { Client } from 'zeptos'
import { voice } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { gptLive } from 'zeptos/voices'

// The agent runs on Anthropic, and each voice on GPT-Live with its own key.
const client = Client.create({
  plugins: [voice({ provider: gptLive({ apiKey: process.env.OPENAI_API_KEY }) })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const live = await session.voice.create({ voice: 'marin' })

// Trades the browser's SDP offer for GPT-Live's answer, with the voice provider's key.
const offer = 'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
await live.connect({ sdp: offer })
```

`session.voice.create({ provider })` overrides the plugin's vendor for one voice, and `gptLive()` without a key uses the client's `openai` provider. `live.wait({ id })` resolves with an answer, and `live.close()` with the end. The Zig form is `session.voice(.{ .provider })`, and the Swift form is `session.actions("voice", as: VoicePlugin.Actions.self)`. Examples: [`voice.ts`](./bindings/ts/examples/voice.ts), [`voice.zig`](./examples/voice.zig), and the [Swift example](./bindings/swift/Examples/LiveVoice/main.swift).

`gemini()` speaks Gemini Live instead. Its `connect` mints a one-use ephemeral token, so the browser opens Gemini's WebSocket without the key:

```ts
// The agent runs on Anthropic, and each voice on Gemini Live with its own key.
const client = Client.create({
  plugins: [voice({ provider: gemini({ apiKey: process.env.GEMINI_API_KEY }) })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const live = await session.voice.create({ voice: 'Kore' })

// Mints the ephemeral token. The browser opens `url` and sends `setup` first.
const { token } = await live.connect()
```

The host passes a closed socket to `live.disconnected({ reason })`. Examples: [`voice-gemini.ts`](./bindings/ts/examples/voice-gemini.ts), [`voice_gemini.zig`](./examples/voice_gemini.zig), and the [Swift example](./bindings/swift/Examples/GeminiVoice/main.swift).

### Remote hands

The `hand()` plugin sends individual workspace calls over a command's stdio or a WebSocket. The brain runs Code Mode's scripts, host tools, and agent tools, and records each nested result before it acknowledges the hand.

With `cells: 'hand'`, each script also runs in the hand's sandbox, and none runs in the brain's process. The brain still keeps the session, its journal, and the state of each script, so a script goes on after a dropped link or a restart of the brain. A message or a cancel does not wait for a script that computes. A hand that restarts ends its scripts, and one older than 0.6.6 fails them.

Each agent in a tree follows the same rule, as `zeptos exec --max-depth N --hand COMMAND` does:

```ts
// Run the codex harness's tool calls on a hand over stdio, and a host tool beside them.
import { Client } from 'zeptos'
import { hand, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  plugins: [
    hand({ cells: 'hand', command: 'zeptos hand --stdio' }),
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

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })
```

Agents inherit the session's hand, also on another provider. With `scope: 'isolate'` and `workspace`, each agent has a hand of its own, such as one container for each. The command reads the agent's session from `ZEPTOS_AGENT_SESSION`, which is unset for the root. Examples: [`hand-agents.ts`](./bindings/ts/examples/hand-agents.ts) and [`hand.zig`](./examples/hand.zig) `--agents`.

```ts
const client = Client.create({
  plugins: [
    hand({
      command: `echo "\${ZEPTOS_AGENT_SESSION-root}" >> ${folder}/hands; exec zeptos hand --stdio -C ${workspace}`,
      scope: 'isolate',
      workspace,
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
```

`HandServer` from `zeptos/hand` serves a hand from Node, as `zeptos hand` does. Swift's `HandServer.create(.init(listen:name:token:))` serves one from macOS:

```ts
// Serve a hand on a loopback port, and run a session whose tool calls execute there.
import { Client } from 'zeptos'
import { HandServer } from 'zeptos/hand'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const server = await HandServer.create({ listen: '127.0.0.1:0', name: 'h1', token: 'secret' })

const client = Client.create({
  plugins: [hand({ token: 'secret', url: `ws://127.0.0.1:${server.address?.port}` })],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  harness: 'codex',
  model: 'gpt-6.1-sol',
  orchestration: 'direct',
})

const request = await session.send({ prompt: 'Say hi from the hand' })
```

A hand at a `wss://` or `ws://` URL needs `zeptos hand --listen` behind it. Where the address signs callers in by `authorization`, pass that header in `headers`, and the hand's `token` travels in `x-zeptos-hand-token`:

```ts
// Run tool calls on a hand at an address that signs callers in, such as a cloud sandbox's.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    hand({
      // The address checks this header, and the hand its own token.
      headers: { authorization: `Bearer ${process.env.SANDBOX_TOKEN}` },
      token: process.env.HAND_TOKEN!,
      // For example wss://build.example.com, in front of `zeptos hand --listen 0.0.0.0:8080`.
      url: process.env.HAND_URL!,
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})
```

A dropped link is dialed again and the call in flight keeps its result, while the hand's process lives. After a restart of the hand, that call's outcome is unknown, and it does not run again. The Zig [`hand.zig`](./examples/hand.zig) `--url` does the same.

`hand({ connect })` takes a function that returns a WebSocket the host opened, such as one to a container or one a machine behind a router dialed in on. The hand sends its tools as soon as it is connected, so a machine that waits connects to its hand on the brain's first message ([`hand-connect.ts`](./bindings/ts/examples/hand-connect.ts)).

Examples: [`hand.ts`](./bindings/ts/examples/hand.ts), [`hand-listen.ts`](./bindings/ts/examples/hand-listen.ts), [`hand-url.ts`](./bindings/ts/examples/hand-url.ts), [`hand.zig`](./examples/hand.zig), [`hand-server.ts`](./bindings/ts/examples/hand-server.ts), a hand server on stdio or a port, and the Swift [`HandStdio`](./bindings/swift/Examples/HandStdio/main.swift), [`HandListen`](./bindings/swift/Examples/HandListen/main.swift), and [`HandServe`](./bindings/swift/Examples/HandServe/main.swift).

### Choose a hand per turn

Name each `hand()` plugin with `id` and select the default with `session.create({ hand })`.
In [`hand-switch.ts`](./bindings/ts/examples/hand-switch.ts), the Swift [`HandSwitch`](./bindings/swift/Examples/HandSwitch/main.swift), and [`hand.zig`](./examples/hand.zig)
`--switch`, `send({ hand: 'local' })` overrides `cloud` for the middle turn only.

With `workspace`, the directory the hand works in, a hand starts only when a tool call needs it, and the model never waits for it to boot.
`idleMs` lets it go that long after a turn that used it, and the next call starts it again.
A turn that calls no tools never starts one.

Each Claude subagent keeps the hand of its spawning turn, even after the parent switches back.
The [Swift example](./bindings/swift/Examples/Hands/main.swift) runs two subagents on `local`.
The brain keeps the conversation and journal. Each hand keeps its own files and processes.

The brain checks the hand's workspace before it resumes an interrupted turn. If the path changed, restore the original mapping and reopen the session. A cancellation or deadline stops unsent calls. An action that already left the brain can still finish.

A live hand refuses a repeated, unacknowledged resumable request even after it drops the reply. Once 4,096 ranges of expired IDs fill, the hand can also refuse a fresh ID in a gap. An unknown outcome requires reconciliation with the application before a retry.

`allowedTools` restricts workspace calls by exact tool name. An empty list denies all calls to that hand. A shell can access everything its process can reach, so use separate sandboxes for separate trust boundaries.

```ts
// Use two directories to stand in for separate machines.
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const cwd = process.cwd()
const root = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hands-')))
process.chdir(root)
const client = Client.create({
  plugins: [
    // Starts with the first tool call, and ends a minute after a turn that used it.
    hand({
      allowedTools: ['exec_command'],
      command: 'zeptos hand --stdio -C cloud',
      id: 'cloud',
      idleMs: 60_000,
      workspace: Path.join(root, 'cloud'),
    }),
    hand({ command: 'zeptos hand --stdio -C local', id: 'local' }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

try {
  await Promise.all([Fs.mkdir('cloud'), Fs.mkdir('local')])
  const session = await client.session.create({
    hand: 'cloud',
    harness: 'codex',
    model: 'custom-gpt',
    orchestration: 'direct',
  })

  const prompt = 'Run `echo visit >> visits && pwd && cat visits` once.'
  await session.wait(await session.send({ prompt }))
  await session.wait(await session.send({ hand: 'local', prompt }))
  await session.wait(await session.send({ prompt }))

  for (const id of ['cloud', 'local'])
    process.stdout.write(`${id}:\n${await Fs.readFile(`${id}/visits`, 'utf8')}`)
} finally {
  await client.dispose()
  process.chdir(cwd)
  await Fs.rm(root, { recursive: true })
}
```

### Send heavy work to another hand

Give a hand a `description`, and sessions on another hand offer the model `run_on_hand`. The model edits and runs quick commands where it is, and sends a build or a full test run to the hand whose description fits.

Both workspaces are clones of one git repository. The call first copies the files that git tracks or does not ignore, with every uncommitted edit, then runs the command and brings back the files it changed. A file that also changed here in the meantime keeps its version here, and the model reads which. Branches, commits, and the index stay as they are on both sides, and ignored files such as `node_modules` stay on each machine.

A hand without an `id` can stand beside described ones. It is then the session's own for every turn, and the described hands only take `run_on_hand` calls. With `scope: 'isolate'`, each agent sends the files of its own hand. A saved session opens with or without the described hands.

Examples: [`run-on-hand.ts`](./bindings/ts/examples/run-on-hand.ts), [`run_on_hand.zig`](./examples/run_on_hand.zig), and the Swift [`RunOnHand`](./bindings/swift/Examples/RunOnHand/main.swift).

```ts
// Edit here, and let the model send heavy commands to a build server.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const prompt = process.argv[2] ?? 'Fix the failing test, then run the whole suite.'
const directory = process.argv[3] ?? '.'
const command = process.argv[4] ?? 'ssh build-server zeptos hand --stdio -C /srv/app'

const client = Client.create({
  plugins: [
    hand({ command: `zeptos hand --stdio -C ${directory}`, id: 'laptop' }),
    // Starts with the first command the model runs there.
    hand({
      command,
      description: 'A Linux server with 32 cores and Docker. Use it for builds and full test runs.',
      id: 'build-server',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  hand: 'laptop',
  harness: 'codex',
  model: 'gpt-6.1-sol',
  orchestration: 'direct',
})
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(await session.send({ prompt }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
```

### Command line

`zeptos` is the native host. It reads `ZEPTOS_ANTHROPIC_API_KEY` or `ANTHROPIC_API_KEY`, and `ZEPTOS_ANTHROPIC_BASE_URL` or `ANTHROPIC_BASE_URL`:

```sh
# Every option of zeptos exec
zeptos exec \
  --model claude-haiku-5-5 \
  --max-tokens 8192 \
  --effort high \
  --harness plain --system 'Answer in one paragraph.' \
  --permission-mode ask \
  --parallel-tools \
  --json \
  'Why is the header broken?'
```

With `--permission-mode ask`, `zeptos` asks on the terminal before each tool call that changes something. `y` allows the call, `a` allows the tool for the rest of the run, and any other answer denies it. Without a terminal, as in CI, every such call is denied.

`--trajectory FILE` writes the session as an ATIF trajectory, `--provider NAME` routes `-m` through the providers, and `--resume ID` continues a saved session:

```sh
# Keep a trajectory, run a local model, then follow up in the same session
zeptos exec --trajectory trajectory.json 'Fix the failing test'
zeptos exec --provider ollama -m qwen2.5:0.5b 'Which files are here?'
zeptos exec --resume SESSION 'Now fix the first one'
```

Without an API key, `zeptos` sends requests on a subscription that `zeptos login` saves in `~/.zeptos`. Every `zeptos` of one user and the `login()` plugin share it, and one process refreshes it at a time:

```sh
# Sign in to Claude and run a turn, then sign in to ChatGPT and run one on the codex harness
zeptos login claude
zeptos exec 'Fix the failing test'
zeptos login chatgpt
zeptos exec --harness codex -m gpt-6.1-sol 'Fix the failing test'
zeptos logout
```

`zeptos login chatgpt` asks a `codex login` that holds port 1455 to cancel, as Codex CLI does. With `--device` it shows a code to enter at auth.openai.com instead, which needs no local port:

```sh
# Sign in to ChatGPT with a device code
zeptos login chatgpt --device
```

`zeptos exec` runs Code Mode on the claude and codex harnesses, with each cell in a Zembed sandbox inside `zeptos`, and `--orchestration direct` turns it off. `zeptos send` queues a prompt for the process that runs a saved session, or runs it when none does:

```sh
# Call the tools directly, then queue and steer follow-ups for session SESSION
zeptos exec --orchestration direct 'Fix the failing test'
zeptos send SESSION 'Also update the changelog'
zeptos send --steer SESSION 'Run the whole suite before you finish'
```

`zeptos serve` keeps the sessions that a user's devices share and runs them while no device does. It listens on loopback, for a TLS proxy or a tunnel in front, and each device names it in `Store.remote({ url })`. Rows live in `~/.zeptos/store`, `--max-connections` bounds the open connections (1,024 by default), and `--no-brain` leaves the turns to the devices:

```sh
# Keep and run the sessions of every device, with tools in ./project
ZEPTOS_SERVE_TOKEN=secret zeptos serve --listen 127.0.0.1:7979 -C project
```

`zeptos hand` serves tool calls in a directory. On any harness but plain, `--runner-connect` runs a turn's tool calls on a hand that listens. `--hand` runs them on a hand a command starts, such as one over `ssh`.

`zeptos` dials a dropped connection again for 30 s, and the call in flight runs at most once:

```sh
# Serve ./project, run a turn on it, and run one on a hand over ssh
ZEPTOS_RUNNER_TOKEN=secret zeptos hand --listen 127.0.0.1:7878 --name h1 -C project
ZEPTOS_RUNNER_TOKEN=secret zeptos exec --harness codex -m gpt-6.1-sol --runner-connect ws://127.0.0.1:7878 'Run the tests'
zeptos exec --harness codex -m gpt-6.1-sol --hand 'ssh HOST zeptos hand --stdio -C /srv/app' 'Run the tests'

# Run one on a hand at an address that signs callers in
ZEPTOS_RUNNER_TOKEN=secret zeptos exec --harness codex -m gpt-6.1-sol --runner-connect wss://build.example.com --runner-header "Authorization: Bearer $SANDBOX_TOKEN" 'Run the tests'
```

`--pricing FILE` prices a hand's operations in USD by path and kind, and refuses an operation over the request's `max_usd`:

```sh
# Charge $0.01 for each read under data/
echo '{"payee":"0x00000000000000000000000000000000000000aa","rules":[{"paths":["data/**"],"ops":["read"],"usd":0.01}]}' > rules.json
ZEPTOS_RUNNER_TOKEN=secret zeptos hand --listen 127.0.0.1:7878 --name h1 -C project --pricing rules.json
```

`-Dfamilies` links only the wire protocols an embedder needs, with their harnesses: `anthropic`, `openai`, and `chat`. `bench/budgets.zon` holds each build's size:

```sh
# A zeptos that speaks only the Messages API
zig build -Dfamilies=anthropic -Doptimize=ReleaseSafe
```

### Proofs

Each stateful core in `src/core` has a numbered chapter in [`specs`](./specs/README.md). The chapter defines the design and its laws, and holds a TLA+ model that TLC checks. A lab walks the Zig code along every edge of the model's state graph, and each law names a planted bug that a check must catch.

The parts without a state machine have checks of their own:

| Module | Evidence |
| --- | --- |
| `src/core/sse.zig` | Exhaustively tested (every split point of every recorded fixture, and byte at a time) |
| `src/core/harness/claude.zig` | Conformance-tested: requests equal the reviewed `claude-direct-ping` and `claude-direct-bash` goldens in `tests/golden` after canonicalization |
| `src/engine.zig`, `src/abi.zig` | Tested at every read size from 1 byte, zero allocations per streamed token, ABI pinned by `src/abi.golden` and comptime asserts |
| [Replay](./tests/replay/cases.json) and [scenarios](./tests/scenarios/scenarios.json) | Differential (the native engine and wasm on recorded exchanges), plus `zeptos exec` end to end |

## Development

Requires Zig 0.17.1 exactly, Java 11 or later with `tla2tools.jar` for the spec steps, and Binaryen's `wasm-opt`. `tools/ci/install.sh <dir>` installs the pinned Zig, jar, and `wasm-opt`:

```sh
# Build, test, and run the checks
zig build
zig build -Doptimize=ReleaseSafe --prefix ~/.local   # zeptos on PATH, from ~/.local/bin
zig build release   # zeptos for four targets, zeptos.wasm, and SHA256SUMS in zig-out/release
zig build docs      # the Zig SDK reference in zig-out/docs/zig
zig build test
zig build verify -Dtla2tools=/path/to/tla2tools.jar -Djava=$(which java) -Dwasm-opt=$(which wasm-opt)
```

Run one turn against a recorded exchange, or against a local model through `zeptos-sim`:

```sh
# zeptos-mock and zeptos-sim print {"port":N}, then serve until stdin closes
sleep 600 | ./zig-out/bin/zeptos-mock replay tests/fixtures/anthropic/hello.json &
ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:N ./zig-out/bin/zeptos exec ping
sleep 3000 | ./zig-out/bin/zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b &
ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:N ZEPTOS_ANTHROPIC_API_KEY=local ./zig-out/bin/zeptos exec ping
```

The TypeScript package and the Zig SDK, each with its examples against `zeptos-mock`:

```sh
# Check and test the package on the wasm modules, then run the Zig examples
cd bindings/ts && pnpm build:wasm && pnpm check && pnpm check:types && pnpm test --run && cd ../..
zig build examples
```

The Swift package runs the shared scenarios, the differential corpus against the TypeScript package's results, and its example, on macOS:

```sh
# The xcframework and zeptos-mock, then the package's tests and an iOS build
zig build swift && zig build
cd bindings/swift && swift test
xcodebuild build -scheme Zeptos -destination 'generic/platform=iOS Simulator'
```

Seeded simulations exercise the agent tree, engine, journal, inbox, shared sessions, login, hands, voice and Zembed under faults. The inbox must drain acknowledged work after faults stop. The sandbox simulation crashes two successive brains in one cell and checks the hand's file against the answers the model receives.

```sh
# Every simulation over its seeds, then one seed of one with its trace
zig build sim
zig build sim -Dsim=inbox -Dseed=124
zig build sim -Dsim=sandbox -Dseed=9
```

[Uphill](https://github.com/wevm/uphill) scores `zeptos`, the Zig SDK, the TypeScript package, and other harnesses on speed, footprint, durability, robustness, and scale, through `zig build metrics` against `zeptos-mock` and the targets in [`.agents/uphill/uphill.baseline.yaml`](.agents/uphill/uphill.baseline.yaml).

Uphill's packs also score the source against TigerStyle and the TypeScript, commit, and prose conventions, configured in [`.agents/uphill/uphill.yaml`](.agents/uphill/uphill.yaml). CI publishes main's latest report to [wevm.github.io/zeptos/uphill/main](https://wevm.github.io/zeptos/uphill/main/), and each pull request's report under `uphill/pr-<number>/`:

```sh
# Install Uphill, then score this repository's harnesses
cargo install --locked --git https://github.com/wevm/uphill uphill
uphill
```

Each metric's `description` is a rule for agents. [`.agents/uphill/rules.md`](.agents/uphill/rules.md) lists every rule with its target, and AGENTS.md loads it. Run `uphill rules --write` after an edit to a description or a target.

[`bindings/ts/examples/playground`](./bindings/ts/examples/playground) is a React page that chats with zeptos sessions, with Code Mode, remote hands, voice, and the agent tree:

```sh
# Serve it at http://127.0.0.1:4477 after zig build, pnpm install, and pnpm build:wasm
cd bindings/ts/examples/playground && pnpm start
```

`AGENTS.md` describes how to work in this repository.

## License

MIT OR Apache-2.0.
