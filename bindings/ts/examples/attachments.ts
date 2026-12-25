/**
 * Sends a PNG or a PDF with a prompt: the model reads the file before the text, and
 * `input.accepted` names it by its media type and SHA-256. Without a path it sends a 1x1 PNG.
 *
 * Usage: `pnpm example examples/attachments.ts [PATH]`
 * @module
 */
// Send a file with a prompt: a PNG or a PDF, as base64.
import * as Fs from 'node:fs/promises'
import * as Path from 'node:path'
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

/** A 1x1 PNG, for a run without a file. */
const dot =
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const path = process.argv[2]
const attachment = path
  ? {
      data: (await Fs.readFile(path)).toString('base64'),
      mediaType: path.endsWith('.pdf') ? ('application/pdf' as const) : ('image/png' as const),
      name: Path.basename(path),
    }
  : { data: dot, mediaType: 'image/png' as const }
const request = await session.send({ attachments: [attachment], prompt: 'What is in this file?' })

for await (const event of session.events(request)) {
  if (event.type === 'input.accepted')
    for (const file of event.payload.attachments ?? [])
      process.stdout.write(`attached ${file.mediaType} ${file.sha256.slice(0, 12)}\n`)
  if (event.type === 'assistant.message') process.stdout.write(`${event.payload.text}\n`)
}

await client.dispose()
