/**
 * A headless coding agent on the current directory: one client with the default workspace, one
 * session, one prompt. The answer streams to stdout, and each tool call writes `· <Tool>` to
 * stderr, as `zeptos exec` does. `examples/basic.zig` is the same program on the Zig SDK.
 *
 * Usage: `pnpm example examples/basic.ts [-m MODEL] PROMPT`
 * @module
 */
// A coding agent that answers one prompt, with its tool calls on stderr.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const args = process.argv.slice(2)
const [model, prompt] = args[0] === '-m' ? [args[1], args[2]] : [undefined, args[0]]
if (!prompt) {
  process.stderr.write('usage: basic [-m MODEL] PROMPT\n')
  process.exit(2)
}

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

// The fixtures this example runs on have the model call each tool itself.
const session = await client.session.create({ model, orchestration: 'direct' })

const request = await session.send({ prompt })
let wrote = false
for await (const event of session.events(request))
  if (event.type === 'assistant.delta') {
    process.stdout.write(event.payload.text)
    wrote = true
  } else if (event.type === 'tool.call') process.stderr.write(`· ${event.payload.tool}\n`)
if (wrote) process.stdout.write('\n')

const finished = await session.wait(request)
await client.dispose()
if (finished.status !== 'completed') {
  process.stderr.write(`basic: ${finished.result?.error}\n`)
  process.exit(1)
}
