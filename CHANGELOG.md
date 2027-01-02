# Changelog

## 0.6.14

### Features

- Listed the same skills for every model (#270).

  ```ts
  workspace({ root: '.', rules: true, sharedSkills: true })
  ```

## 0.6.13

### Fixes

- Delivered an agent's unread message after a restart (#269).

## 0.6.12

### Fixes

- Resumed a turn that was cancelled while a cell waited.
- Continued a stopped turn on a Claude subscription.
- Attached a hand to `zeptos exec` without a model option.
- Refused a patch to a line that is not UTF-8 without a crash.
- Started an agent whose output contract is an object without fields.

## 0.6.11

### Features

- Let a host tool wait until its work ends (#266).

  ```ts
  tool({ name: 'clone', description: 'Clones a repository.', run: clone, waits: true })
  ```

## 0.6.10

### Fixes

- Ran `run_on_hand` from a folder that holds one clone (#265).

## 0.6.9

### Features

- Let an unnamed hand run beside described hands (#264).

## 0.6.8

### Features

- Added Grok 5 Beta to the xAI provider.

  ```ts
  const session = await client.session.create({ effort: 'max', model: 'grok-5-beta', provider: 'xai' })
  ```

## 0.6.7

### Features

- Let a lead label the agents it starts (#262).

  ```ts
  const session = await client.session.create({ agentLabels: ['thread', 'helper'], maxDepth: 1 })
  ```

## 0.6.6

### Features

- Ran Code Mode scripts on the hand (#261).

  ```ts
  hand({ cells: 'hand', command: 'zeptos hand --stdio' })
  ```

  ```zig
  zeptos.plugins.hand(.{ .cells = .hand, .command = "zeptos hand --stdio" })
  ```

  ```swift
  try hand(.init(cells: .hand, command: "zeptos hand --stdio"))
  ```

## 0.6.5

### Fixes

- Refused an MCP server's request after a cancel stopped the refusal (#260).

## 0.6.4

### Fixes

- Stopped an agent at once while its model is silent (#259).

## 0.6.3

### Fixes

- Started the next prompt at once after a cancel without a store (#258).

## 0.6.2

### Features

- Canceled a turn without telling the model it was interrupted (#256).

  ```ts
  await session.cancel({ note: false, requestId })
  // The model reads the prompt alone.
  await session.send('Use Postgres.')
  ```

## 0.6.1

### Fixes

- Read Swift tree nodes saved without a harness, model, or provider (#257).

## 0.6.0

### Breaking changes

- Replaced the hooks option with client.on listeners (#254).

  ```diff
   const client = Client.create({
  -  hooks: {
  -    PreToolUse: [
  -      {
  -        hooks: [
  -          () => ({
  -            hookSpecificOutput: {
  -              hookEventName: 'PreToolUse',
  -              permissionDecision: 'deny',
  -              permissionDecisionReason: 'Not here.',
  -            },
  -          }),
  -        ],
  -        matcher: 'Bash',
  -      },
  -    ],
  -  },
     providers: [anthropic({ apiKey })],
   })
  +client.on('tool.call', (event) => {
  +  if (event.tool === 'Bash') return { deny: 'Not here.' }
  +})
  ```

## 0.5.19

### Fixes

- Resumed a turn that denied or lost a call after a shortened result (#255).

## 0.5.18

### Fixes

- Started one command at a time on macOS (#253).

## 0.5.17

### Features

- Ran the grok, generic, and gemini harnesses on a hand (#252).

  ```ts
  const client = Client.create({
    plugins: [hand({ command: 'ssh box zeptos hand --stdio' })],
    providers: [xai({ apiKey })],
  })
  const session = await client.session.create({ model: 'grok-4.7' })
  ```

## 0.5.16

### Features

- Let a lead start agents on another provider (#249).

  ```ts
  const client = Client.create({ providers: [anthropic({ apiKey }), openai({ apiKey: openaiKey })] })
  const session = await client.session.create({ maxDepth: 1 })
  // The lead may now start its agents on GPT, which spends on `openaiKey`.
  await session.send({ prompt: 'Have GPT review the parser' })
  ```

## 0.5.15

### Features

- Started agents on another provider (#247).

  ```ts
  const client = Client.create({ providers: [anthropic({ apiKey }), openai({ apiKey: openaiKey })] })
  const session = await client.session.create({ maxDepth: 1 })
  await session.child.create({ model: 'gpt-6.1-sol', prompt: 'Say hello.', provider: 'openai' })
  ```

## 0.5.14

### Fixes

- Reopened an agent tree that holds more agents than its limit (#248).

## 0.5.13

### Fixes

- Ran an agent's tool calls on its own model and shared the wait after a 429 (#243).

## 0.5.12

### Features

- Told the model that the turn before its prompt was interrupted (#241).

  ```ts
  await session.cancel({ requestId })
  // The model reads that the turn before was interrupted.
  await session.send('Say kiwi.')
  ```

## 0.5.11

### Features

- Offered agent trees on the plain harness (#238).

  ```ts
  const session = await client.session.create({
    harness: 'plain',
    maxDepth: 1,
    model: 'claude-opus-5-5',
    system: 'Split the question among agents, then answer in one paragraph.',
  })
  ```

- Offered agent trees on the gemini harness (#234).

  ```ts
  const client = Client.create({
    providers: [google({ apiKey: process.env.GEMINI_API_KEY })],
  })
  const session = await client.session.create({
    harness: 'gemini',
    maxDepth: 1,
    model: 'gemini-3.8-flash',
  })
  ```

### Fixes

- Told an agent whether a prompt's result comes to it (#239).

## 0.5.10

### Fixes

- Counted xAI's reasoning tokens and accepted a float output limit (#237).

## 0.5.9

### Fixes

- Accepted an agent result that reads as a number on xAI (#236).

## 0.5.8

### Fixes

- Read tool calls that xAI sends inside a message (#235).

## 0.5.7

### Features

- Offered agent trees on the generic harness (#233).

  ```ts
  const client = Client.create({
    providers: [openaiCompatible({ baseUrl: 'http://localhost:8080/v1' })],
  })
  const session = await client.session.create({
    harness: 'generic',
    maxDepth: 1,
    model: 'custom-chat',
  })
  ```

## 0.5.6

### Fixes

- Sent a late device the reply so far, and survived a reset connection (#232).

## 0.5.5

### Fixes

- Finished a waiting prompt when the message of an earlier one lands late (#229).

## 0.5.4

### Features

- Offered agent trees on the grok harness (#231).

  ```ts
  const client = Client.create({
    providers: [xai({ apiKey: process.env.XAI_API_KEY })],
  })
  const session = await client.session.create({ maxDepth: 1, model: 'grok-4.7' })
  ```

## 0.5.3

### Features

- Gave each agent a hand of its own (#230).

  ```ts
  hand({ command: './container.sh "$ZEPTOS_AGENT_SESSION"', scope: 'isolate', workspace: '/work' })
  ```

## 0.5.2

### Fixes

- Read a steer and a cancel while a hand runs a call (#227).

## 0.5.1

- Removed fx mentions and credited ported code in THIRD_PARTY_NOTICES.md.

## 0.5.0

### Features

- Added the gemini harness over Google's Interactions API.

  ```ts
  // Run Gemini over Google's Interactions API.
  import { Client } from 'zeptos'
  import { google } from 'zeptos/providers'

  const client = Client.create({ providers: [google({ apiKey: process.env.GEMINI_API_KEY })] })
  const session = await client.session.create({ harness: 'gemini', model: 'gemini-3.8-flash' })
  ```

- Ran DeepSeek models on Codex CLI's tools over the Responses API.

  ```ts
  const client = Client.create({
    providers: [deepseek({ apiKey: process.env.DEEPSEEK_API_KEY })],
  })
  const session = await client.session.create({ harness: 'codex', model: 'deepseek-flash' })
  ```

### Breaking changes

- Ran Grok models on a native grok harness over xAI's Responses API.

  ```diff
   // `xai()` runs `grok`. Name `generic` to keep it, or to reopen a session saved on it.
  -const session = await client.session.create({ model: 'grok-4.7' })
  +const session = await client.session.create({ harness: 'generic', model: 'grok-4.7' })
  ```

## 0.4.0

### Breaking changes

- Updated Zembed to 0.44.2.

  ```diff
   // Upgrade `zembed` beside `zeptos`. A refused image or heap size throws Zembed's new error.
  -if (error.name === 'Errors.HostError' && error.code === 'invalid-limit') retry()
  +if (error.name === 'Runtime.HostError' && error.code === 'limit') retry()
  ```

## 0.3.3

### Features

- Ran the generic harness on Codex CLI's prompt and tools.

## 0.3.2

### Features

- Updated the provider index (#221).

## 0.3.1

### Features

- Sent a shared session's prompt to the model sooner (#220).

## 0.3.0

### Breaking changes

- Prompted agents and switched models from any device of a shared session (#217).

  ```ts
  await session.settings({ model: 'claude-sonnet-5-5' })
  await session.child.send({ id: 1, prompt: 'Now say bye.' })

  // Follow the agent's turn, by the session id that the program lists.
  const agent = await device.session.create({ id: sessionId, inbox: false })
  ```

## 0.2.1

### Fixes

- Kept a waiting prompt when two processes of a device write at once (#218).

## 0.2.0

### Breaking changes

- Sent a prompt's files ahead of it in shared sessions (#216).

  ```ts
  const attachments = [{ data, mediaType: 'image/png' }] as const
  await session.send({ attachments, prompt: 'What is in this file?' })

  // On another device, with the digest that the prompt's event names.
  const file = await other.file({ sha256 })
  ```

## 0.1.0

### Breaking changes

- Mounted the store server in a program that hosts its sessions (#215).

  ```ts
  server({
    authorize: () => ({ author: 'ana', caller: 'phone' }),
    host: { open: () => ({ client: project, model: 'claude-opus-5-5' }) },
    path: '/sync',
  })
  ```

  ```diff
   server({
     authorize,
  -  session: ({ namespace }) => ({ model: modelOf(namespace) }),
  +  host: { open: ({ namespace }) => ({ model: modelOf(namespace) }) },
   })
  ```

## 0.0.56

### Features

- Recorded when each event was published (#203).

  ```ts
  const { events } = await Store.history(client.store, { sessionId: 'main' })
  const [first, last] = [events[0]?.at, events.at(-1)?.at]
  ```

## 0.0.55

### Features

- Took back a prompt of a shared session that was never sent (#190).

  ```ts
  await session.cancel({ requestId: 'r1' })
  ```

## 0.0.54

### Features

- Sent later requests on an open connection (#188).

## 0.0.53

### Fixes

- Said that an interrupted agent is idle (#202).
- Let a new session on a hand write over an unread file (#201).
- Refused rows of `zeptos serve` that went bad (#200).

## 0.0.52

### Features

- Waited up to an hour for a network before a model call fails (#199).

## 0.0.51

### Fixes

- Synced the home when a sign-out finds no login (#198).

## 0.0.50

### Fixes

- Refused a journal whose last append went bad (#197).

## 0.0.49

### Fixes

- Synced the directory of a saved login (#195).

## 0.0.48

### Fixes

- Kept an open turn's state when a session closes early or fails to open (#191).

## 0.0.47

### Fixes

- Counted cached OpenAI tokens once toward compaction (#189).

## 0.0.46

### Fixes

- Resumed no script of a turn that crashed six times (#187).

## 0.0.45

### Fixes

- Kept the crash count of one turn out of the next when a store call fails (#185).

## 0.0.44

### Features

- Ended a turn that stops its process six times in a row (#183).

  ```ts
  // Hear about a turn that stopped its process six times in a row.
  session.on('events', (events) => {
    for (const event of events)
      if (event.type === 'run.failed' && event.payload.error.code === 'crashes')
        console.error(event.payload.error.message)
  })
  ```

## 0.0.43

### Features

- Reported a steered prompt that a hook blocked, with the reason (#182).

## 0.0.42

### Fixes

- Kept the lock of a login that a waking process no longer owns (#181).

## 0.0.41

### Fixes

- Kept an append's body whole for its retry (#179).

## 0.0.40

### Fixes

- Waited for another process's write when a SQLite store opens (#177).
- Asked for a Read before a resumed session overwrites a file (#175).

## 0.0.39

### Fixes

- Freed a queued store when the list for its batch cannot grow.
- Reported the output a restart took after a second crash.
- Ended an agent's interrupt when its log refuses a row.

## 0.0.38

### Fixes

- Kept the name of a renewed MCP session for a late notice (#172).

## 0.0.37

### Fixes

- Asked UserPromptSubmit hooks about a prompt sent during a turn (#171).
- Opened a new MCP session after a server forgot one (#170).
- Withdrew an open permit when a cancel ends a replay (#169).
- Started no trimmed summary request with a system message (#168).
- Kept a denial's reason when a cancel ends a held turn (#167).

## 0.0.36

### Fixes

- Told an MCP server of a call that its caller gave up (#166).

## 0.0.35

### Fixes

- Bound an MCP server's opening notice and its HTTP answers (#164).

## 0.0.34

### Fixes

- Queued a message again when another owner takes over from its claimer (#163).
- Gave each MCP request one deadline (#161).

## 0.0.33

### Fixes

- Ended a Postgres call that gets no answer within 20 s (#160).

## 0.0.32

### Fixes

- Refused a patch that deletes a missing file and adds it (#159).

## 0.0.31

### Fixes

- Failed a turn cleanly when one allocation fails (#157).

## 0.0.30

### Fixes

- Named the working directory of a session resumed elsewhere (#152).
- Kept the hook texts of finished calls after a cancel (#154).
- Kept every salvaged copy and each new directory's name (#153).
- Kept a denied call's reason through a restart (#150).

## 0.0.29

### Fixes

- Reported a blocked queued prompt as failed after a crash (#149).
- Cut an answer of the store server at 1 MiB of UTF-8 (#148).
- Kept the temporary file of a login's next owner (#147).

## 0.0.28

### Fixes

- Answered a structured output call that a crash cut off (#143).

## 0.0.27

### Fixes

- Took a Responses event as large as the reply it repeats (#141).
- Kept at most 1 MiB of channel messages for a slow reader (#139).

## 0.0.26

### Fixes

- Kept a child's answer and its open request through a restart (#136).
- Put system messages after the user messages that follow them (#135).
- Left out SessionStart context that the conversation already holds (#122).
- Ended late server connections while the store never answers (#128).
- Kept a sign-in or sign-out that overtook a refresh (#126).
- Logged the end of an agent's turn that the log lost (#125).
- Ended a server connection that stops sending or reading (#124).
- Matched the TypeScript server in close and in the length of a topic's queue (#123).

## 0.0.25

### Fixes

- Read unnamed PDFs, bookmarked PDFs and notebooks correctly (#119).
- Named the model of a session that opens again on another one (#110).

## 0.0.24

### Features

- Reported what each request costs in dollars (#114).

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

### Fixes

- Kept the server running when a request's body never comes (#115).
- Ended a program under kcov when a test kills it (#111).
- Resumed a turn whose hook shortened a result past the limit (#112).

## 0.0.23

### Features

- Read images, PDFs and notebooks (#101).

  ```sh
  # Ask about an image in the workspace.
  zeptos exec 'What does the chart in report/plot.png show?'
  ```

### Fixes

- Ended a turn cancelled while it takes its structured output from its log (#103).

## 0.0.22

### Fixes

- Kept an MCP server that breaks small rules, in every binding (#92).

## 0.0.21

- Ran the shared-session proofs and the server's model in Verify.

## 0.0.20

### Fixes

- Reported a lost failure as a failure, with the model that ran it (#89).
- Stored a refusal for its size once.
- Ended a run that is cancelled before its first poll.
- Ended a summary whatever ends its run.
- Kept a prompt that arrives while a yield waits for its records.

## 0.0.19

### Features

- Ran a reply's read-only calls together (#88).

  ```ts
  tool({
    description: 'Returns the weather in a city.',
    effect: 'none', // only reads, so two calls of one reply run at once
    input: z.object({ city: z.string() }),
    name: 'weather',
    run: () => 'Sunny, 21 °C',
  })
  ```

## 0.0.18

### Fixes

- Sent a text for a tool error that has none (#87).
- Kept a PreToolUse hook's context through a restart (#86).
- Looked for a resumed call's verdict in its own reply only (#85).
- Recovered each scope of the serve store before its rows are read (#78).
- Reported a command whose reply a hand lost as unknown, not as never run (#77).

## 0.0.17

### Fixes

- Reported the end of a turn that a crash kept out of the event log (#81).

## 0.0.16

### Fixes

- Asked for a logged summary as the first process did (#76).

## 0.0.15

### Fixes

- Left out cell output that a provider refuses (#73).
- Applied a patch whose hunks hold only context lines (#72).
- Refused an attachment whose base64 has stray last bits (#71).
- Left the text of an unknown content block out of a reply (#70).
- Kept a shared login that a woken process no longer owns (#69).
- Answered a claimed message after the store failed a call (#68).
- Kept a session open when a slow read follows its lease's renewal (#67).

## 0.0.14

### Features

- Updated the provider index (#50).

- Added terminal prompts to `--permission-mode ask` (#18).

  ```sh
  zeptos exec --permission-mode ask 'Fix the failing test'
  ```

### Fixes

- Left the codex rules out of a harness switch and bound the names of imports (#64).
- Refused a damaged checkpoint that starts a journal (#53).
- Ran startup hooks again when a crash lost their context (#52).

## 0.0.13

### Features

- Added loading of AGENTS.md, CLAUDE.md, and skills (#17).

  ```ts
  const client = Client.create({
    plugins: [workspace({ root: '.', rules: true })],
    providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  })
  ```

### Fixes

- Ran run_on_hand again after a call was killed while git wrote a ref (#54).
- Stopped a brain that the server started again when the server closes (#60).
- Kept a tool's result when a cancel ends its PostToolUse hooks (#59).
- Repeated the compaction a resumed turn's log holds (#58).
- Ended a turn cancelled during a resume with the results its log holds (#57).
- Asked SessionStart hooks again after a cancel ended their run (#56).
- Took a call's stored verdict on resume instead of asking again (#55).

## 0.0.12

### Features

- Sent the effort option to Chat Completions models (#40).

  ```ts
  const session = await client.session.create({
    effort: 'high',
    model: 'openai/gpt-oss-120b',
    provider: 'groq',
  })
  ```

- Saved a provider's key with zeptos login and added providers in providers.json (#39).

  ```sh
  # Save Groq's key, then run a request on it
  zeptos login groq
  zeptos exec --provider groq -m openai/gpt-oss-120b 'Fix the failing test'
  ```

- Added an index of over 300 model providers and Provider.define (#28).

  ```ts
  import { groq } from 'zeptos/providers'

  const client = Client.create({ providers: [groq({ apiKey })] })
  const session = await client.session.create({
    model: 'openai/gpt-oss-120b',
    provider: 'groq',
  })
  ```

- Ran Chat Completions models from 21 hosts and sent each its own reasoning back (#10).

  ```ts
  // DeepSeek gets its own reasoning back in each tool round.
  const client = Client.create({
    providers: [openaiCompatible({ apiKey, baseUrl: 'https://api.deepseek.com' })],
  })
  const session = await client.session.create({ harness: 'generic', model: 'deepseek-reasoner' })
  ```

### Fixes

- Kept a prompt whose send had no answer when its device turns brain (#48).
- Stopped a session's command when the store stays silent past its lease (#47).
- Answered a Responses call whose arguments are not JSON (#46).
- Skipped unknown events, blocks and items of any shape in model streams (#44).

## 0.0.11

### Fixes

- Kept a faulty model reply out of history (#43).
- Numbered a session's cells on after a reopen (#42).

## 0.0.10

### Fixes

- Ran waiting run_on_hand calls one at a time after a killed one (#24).

## 0.0.9

### Fixes

- Kept a turn open that ends while a restart replays it (#38).
- Ran delegated commands after a cell deletes or moves a seeded file (#37).
- Opened an MCP server that sends no instructions (#36).
- Closed the connection of a request cut off inside its body (#33).
- Ended a stream that opens while the app revokes its caller (#31).
- Started a server's brain again after one that could not take the lease (#30).
- Ran a turn on the server after its device closes (#29).
- Closed a session whose task is canceled (#27).
- Reported a delegated command's reply over 1 MiB as an error (#23).
- Refused to share a session on a store without appendFenced (#26).
- Answered every tool call of a reply that was cut off (#25).
- Refused a WebSocket frame header that the held fragments leave no room for (#22).
- Replayed a stored outcome that a later step's nested record precedes (#21).
- Counted an enforcement message and a blocked stop again on resume (#16).

## 0.0.8

- Fixed a shared session that ran an input after its own brain refused the message another process of the device sent for it.

- Fixed a shared session that ran an input it had reported as refused, when a second process of the device took over during a clock step or a sleep.

## 0.0.7

- Changed the `generic` harness's prompt and tool texts, which `openaiCompatible()` and `ollama()` send, to name zeptos where they named fx.

- Added `zeptos-mock` and the recorded Claude Code sessions to the Zig package, so a consumer's tests can build and run them.

- Renamed the `zc` command to `zeptos`, with its release assets (`zeptos-<arch>-<os>`), its Zig build artifacts, and its `ZC_` environment variables, which still apply when their `ZEPTOS_` names are unset. Sessions and logins stay in `~/.zeptos`, and `tools/install.sh` links an earlier `zc` to `zeptos`.

  ```diff
  - ZC_ANTHROPIC_API_KEY=… zc exec 'Fix the failing test'
  + ZEPTOS_ANTHROPIC_API_KEY=… zeptos exec 'Fix the failing test'
  - ssh HOST zc hand --stdio
  + ssh HOST zeptos hand --stdio
  - b.installArtifact(zeptos.artifact("zc"));
  + b.installArtifact(zeptos.artifact("zeptos"));
  ```

## 0.0.6

- Fixed the Zig host's sign-in, which lost a cancel that arrived while the browser opened.

## 0.0.5

- Added `wss://` addresses, host names, `headers`, and `caFile` to `hand()`, and the header `x-zeptos-hand-token` to hand servers.

## 0.0.4

- Added `workspace` and `idleMs` to `hand()`, which start a hand with the first tool call that needs it and let it go after a turn.

- Cut the wait of `inbox.send` for an owner's answer from at least 100 ms to a few milliseconds.

- Fixed a Zig server on macOS that crashed in a Debug build, or lost a connection in a release build, when a late cancel signal interrupted a connect.

- Fixed a prompt that waited 30 s when it landed as the server's brain released the session.

- Added `description` to `hand()`, which lets the model run heavy commands on that hand with the files of the session's workspace.

- Added `max_connections` to the Zig `Server` and `--max-connections` to `zc serve`.

- Improved `zc serve` and the Zig `Server`, which now write different sessions side by side and wake only a session's own readers.

- Added `zeptos.Heap`, an allocator for Zig programs with many more threads than processors.

- Added `store.Postgres` to the Zig SDK, on the same tables as `Store.postgres`.

## 0.0.3

- Sent `tool.call` and `tool.result` for each call a Code Mode cell makes, with its `exec` call's id as `parentCallId`, unless `nestedEvents` is `false`.

## 0.0.2

- Added `relay` in `zeptos/channels`, which carries live text and presence between devices through a store server.

- Added `eagerCalls`, which sends a model call while its journal record is still being saved.

- Added `hand({ connect })`, which takes a WebSocket the host opened, such as one to a container or a machine that dialed in.

- Changed calls to one hand to run side by side in place of one at a time.

- Added `meta` on `session.send` and `client.inbox.send`, a JSON object that `input.accepted` returns and the model never reads.

- Fixed a resent prompt that was answered `existing` and never ran, when its first owner stopped after the event log named the request and before the journal held it.

- Added the `server()` plugin, which serves a store through a web-standard `fetch` handler and runs a session when no device does, with `loopback` and `socket` in `zeptos/transports`.

- Added shared sessions, which keep one session in sync on every device: `remote` and `channel` on `Client.create`, `Store.remote`, `session.pending()`, `client.session.list()`, and `client.follow` for an app's own logs.

- Fixed `zc exec` and Zig sessions with an inbox, which answered no prompt or cancel from another process while the model sent nothing.

- Added `zc serve`, the store server and its brain as a command.

## 0.0.1

- Gave Code Mode cells a sandbox with files under `/workspace`, a shell, and Python, and sent each command the sandbox cannot run to the workspace or a hand over a copy of its files, whose changes land back all or none.

- Moved Code Mode cells to the brain with Zembed 0.38.1, exposed `operationId` and `fence` to actions, bound recovery to the workspace and `resourceId`, committed queue changes before acknowledgment, restored request and cell results without advancing replay on Zig session open, and prevented repeated hand calls after reply eviction.

- Added `sandbox({ files })`, which starts each session's sandbox with files under `/workspace`, and declared the sandbox's tools in Code Mode's `exec` without a workspace.

- Moved Code Mode's limits to a new `sandbox()` plugin that takes a Zembed image, gave each session its own sandbox, and made `codeMode()` and `sandbox()` default plugins.

  ```diff
  - codeMode({ interruptChecks, memoryBytes, module })
  + codeMode(), sandbox({ image, interruptChecks, memoryBytes, module })
  - import cell from 'zembed/zembed-core.wasm'
  + import cell from 'zembed/zembed-core-py.wasm'
  ```

- Updated Code Mode to Zembed 0.22.0, so a cell that waits with no pending call and a resumed cell's stored values now work, and `audio()` and `notify()` no longer fail a cell.
