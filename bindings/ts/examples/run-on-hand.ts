/**
 * Two hands in one session: the model edits and runs quick commands on this machine, and picks a
 * larger one for heavy work. Both directories are clones of one git repository. Prints each tool
 * call's status and the answer.
 *
 *     pnpm example examples/run-on-hand.ts PROMPT DIRECTORY COMMAND
 *
 * COMMAND starts the larger machine's hand.
 * @module
 */
// Edit here, and let the model send heavy commands to a build server.
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const prompt = process.argv[2] ?? 'Fix the failing test, then run the whole suite.'
const directory = process.argv[3] ?? '.'
const command = process.argv[4] ?? 'ssh build-server zeptos hand --stdio -C /srv/app'

const client = Client.create({
  plugins: [
    hand({ command: `zeptos hand --stdio -C ${directory}`, id: 'laptop' }),
    // Starts with the first command the model runs there.
    hand({
      command,
      description: 'A Linux server with 32 cores and Docker. Use it for builds and full test runs.',
      id: 'build-server',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  hand: 'laptop',
  harness: 'codex',
  model: 'gpt-6.1-sol',
  orchestration: 'direct',
})
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(await session.send({ prompt }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
