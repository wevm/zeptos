/**
 * A hand for each agent. The root starts two agents, and each runs its commands on a hand of its
 * own, side by side. Each hand is a process here. The command could start a container instead.
 * Prints how many hands each agent started. The root ran no command, so its hand never started.
 * @module
 */
// Start a hand for each agent, named by the agent's session.
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const folder = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-agents-')))
const workspace = Path.join(folder, 'work')
await Fs.mkdir(workspace)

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

try {
  const session = await client.session.create({ maxDepth: 1, model: 'custom-claude' })
  await session.send({ prompt: 'Have two agents work side by side' })
  await session.settle()

  const hands = (await Fs.readFile(`${folder}/hands`, 'utf8')).trim().split('\n')
  for (const { id, sessionId } of session.tree().nodes.slice(1))
    process.stdout.write(`agent ${id}: ${hands.filter((name) => name === sessionId).length}\n`)
  process.stdout.write(`root: ${hands.filter((name) => name === 'root').length}\n`)
} finally {
  await client.dispose()
  await Fs.rm(folder, { recursive: true })
}
