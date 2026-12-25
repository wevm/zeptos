/**
 * Sandbox files: `sandbox({ files })` starts the session's sandbox with a song and its bass part
 * under `/workspace`. A Code Mode cell reads and edits the song with `tools.fs`, counts its chords
 * in Python, and prints the files with the shell. The edits stay in this session's sandbox.
 * Prints each tool call's status and the answer.
 *
 * Usage: `pnpm example examples/sandbox-files.ts PROMPT`
 * @module
 */
// A codex session whose sandbox starts with the song's files.
import { Client } from 'zeptos/lite'
import { codeMode, sandbox } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

const client = Client.create({
  plugins: [
    codeMode(),
    // Each path sits under `/workspace`, and a string is the file's UTF-8 text.
    sandbox({
      files: { '/workspace/parts/bass.txt': 'x..x\n', '/workspace/song.txt': 'Dm9 Bbmaj7' },
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })

// A cell that reads a file the sandbox lacks fails its `exec`.
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const prompt = process.argv[2] ?? 'add an F chord to the song'
const finished = await session.wait(await session.send({ prompt }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
