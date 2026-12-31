/**
 * Labels in an agent tree: with `agentLabels`, the model says what kind of agent it starts, and the
 * host reads the label from `session.child.list()`. Prints each agent's label.
 * @module
 */
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [workspace({ root: '.' })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
// The model reads the labels from its `spawn_agent` tool, and what they mean from its prompts.
const session = await client.session.create({ agentLabels: ['thread', 'helper'], maxDepth: 1 })

await session.send({
  prompt: process.argv[2] ?? 'Label big tasks thread and lookups helper. Fix the test in the log.',
})
await session.settle()

for (const child of session.child.list())
  process.stdout.write(`agent ${child.id}: ${child.label ?? 'no label'}\n`)
await client.dispose()
