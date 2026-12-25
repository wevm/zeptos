/**
 * The brain's sandbox: a Code Mode cell writes files with `tools.fs`, runs Python with
 * `tools.py`, and runs a shell with `tools.sh`, all in one Zembed sandbox. A command the sandbox
 * cannot run, such as `perl build.pl`, goes to the workspace with the sandbox's files, runs
 * over a scratch copy, and its changes land back in the sandbox before the cell reads its result.
 * The workspace's own files never change. Prints each tool call's status and the answer.
 * @module
 */
// A codex session whose cell builds a file in its sandbox with the workspace's perl.
import { Client } from 'zeptos'
import { openai } from 'zeptos/providers'

const client = Client.create({
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({ harness: 'codex', model: 'custom-gpt' })

// The cell's delegated command is a nested call of its `exec`, not an event of its own.
session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const finished = await session.wait(
  await session.send({ prompt: 'Build out.txt from in.txt with build.pl.' }),
)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
