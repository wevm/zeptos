/**
 * Yields a session that keeps its journal in a store at a safe point, as a serverless host does
 * before its time limit: the running request stops before its next model call, with every record
 * stored, and a session created later with the same id continues it. No model call goes out twice
 * and no tool call ends interrupted. The `deadline` option yields the same way at a set time.
 * The client's default store, `Store.memory()`, keeps the journal in this process.
 * @module
 */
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
const stopped = await first.get({ requestId: 'job' })
process.stdout.write(`yielded with job ${stopped?.status}\n`)

// The next process creates the session again, and the request goes on.
const second = await client.session.create({ id: 'main' })
const job = await second.wait({ requestId: 'job' })
process.stdout.write(`job ${job.status}: ${job.result?.ok?.message}\n`)

await client.dispose()
