/**
 * Resumes a session that keeps its journal in a store when a session opens again with the same
 * id, as after a crash: the running request continues, and a tool call the crash cut off ends with
 * the interrupted result instead of running twice. Here the first session is disposed
 * while its Bash call runs, as a killed process would stop, and the second picks the request up.
 * The client's default store, `Store.memory()`, keeps the journal in this process.
 * @module
 */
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
process.stdout.write('stopped during job\n')

for await (const event of second.events({ requestId: 'job' }))
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool} ${event.payload.status}: ${event.payload.result}\n`)
process.stdout.write(`job ${finished.status}: ${finished.result?.ok?.message}\n`)

await client.dispose()
