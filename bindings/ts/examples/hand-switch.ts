/**
 * Runs one turn on a different hand and prints each workspace's visit log.
 * @module
 */
// Use two directories to stand in for separate machines.
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const cwd = process.cwd()
const root = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-hands-')))
process.chdir(root)
const client = Client.create({
  plugins: [
    // Starts with the first tool call, and ends a minute after a turn that used it.
    hand({
      allowedTools: ['exec_command'],
      command: 'zeptos hand --stdio -C cloud',
      id: 'cloud',
      idleMs: 60_000,
      workspace: Path.join(root, 'cloud'),
    }),
    hand({ command: 'zeptos hand --stdio -C local', id: 'local' }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

try {
  await Promise.all([Fs.mkdir('cloud'), Fs.mkdir('local')])
  const session = await client.session.create({
    hand: 'cloud',
    harness: 'codex',
    model: 'custom-gpt',
    orchestration: 'direct',
  })

  const prompt = 'Run `echo visit >> visits && pwd && cat visits` once.'
  await session.wait(await session.send({ prompt }))
  await session.wait(await session.send({ hand: 'local', prompt }))
  await session.wait(await session.send({ prompt }))

  for (const id of ['cloud', 'local'])
    process.stdout.write(`${id}:\n${await Fs.readFile(`${id}/visits`, 'utf8')}`)
} finally {
  await client.dispose()
  process.chdir(cwd)
  await Fs.rm(root, { recursive: true })
}
