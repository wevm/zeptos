/**
 * Relative addressing in an agent tree: with `relativeAddressing`, an agent messages its parent as
 * `"parent"` and lists agents by kinship, such as its siblings at `relation` up 1 down 1. Prints
 * each request's answer, then every node's relation to the deepest agent.
 * @module
 */
import { Client, Tree } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [workspace({ root: '.' })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})
// Two levels, so a worker's parent is an agent that takes messages, not the root.
const session = await client.session.create({ maxDepth: 2, relativeAddressing: true })
session.on('request', (request) => {
  if (request.result?.ok) process.stdout.write(`${request.result.ok.message}\n`)
})

await session.send({
  prompt: process.argv[2] ?? 'Have a lead start a worker that reports to its parent',
})
// `settle` resolves once no agent runs, so each completion's request has ended.
await session.settle()

const tree = session.tree()
const deepest = tree.nodes.find((node) => node.depth === 2)?.id ?? 0
for (const node of tree.nodes) {
  const relation = Tree.relation(tree, { from: deepest, to: node.id })
  process.stdout.write(
    `agent ${node.id} to agent ${deepest}: up ${relation?.up} down ${relation?.down}\n`,
  )
}
await client.dispose()
