/**
 * Creates a child, reads its assigned turn, then sends a private prompt with a stable id.
 * The host sends only a completion notice to a conversation in a separate tree.
 * @module
 */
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
