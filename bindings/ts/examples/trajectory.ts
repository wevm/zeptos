/**
 * Writes a session as a Harbor ATIF-v1.8 trajectory, the document `zeptos exec --trajectory` writes:
 * the `trajectory()` plugin folds the session's log, with each agent it starts embedded as
 * `agent-N`, once the request ends, and the result prints as one JSON line.
 * @module
 */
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

process.stdout.write(`${JSON.stringify(document)}\n`)
await client.dispose()
