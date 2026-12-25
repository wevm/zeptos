/**
 * A coding agent on the current directory whose Bash commands may run in the background
 * headless: a call with `run_in_background` returns at once, and the task's
 * notice reaches the model after a later tool result or at the end of the turn, which the request
 * waits for. Each tool result prints with its status, then each answer. The workspace is the
 * client's default plugin, so the client names no plugin.
 *
 * Usage: `pnpm example examples/background.ts PROMPT`
 * @module
 */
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

await client.dispose()
