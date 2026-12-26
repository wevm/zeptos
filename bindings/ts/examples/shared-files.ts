/**
 * A file sent with a prompt on one device and read on another, with `shared-server.ts` behind
 * `https://brain.example.com`. The phone sends the file ahead of the prompt, a part at a time, so
 * an upload that the network cuts goes on where it stopped. The laptop copies the file on its first
 * read.
 *
 * Usage: `pnpm example examples/shared-files.ts PNG`
 * @module
 */
// Send a file from one device, and read it on another.
import * as Fs from 'node:fs/promises'
import { Client, Store } from 'zeptos'

const remote = Store.remote({
  headers: { authorization: `Bearer ${process.env.BRAIN_TOKEN}` },
  url: 'https://brain.example.com',
})
const phone = Client.create({ providers: [], remote, store: Store.memory() })
const laptop = Client.create({ providers: [], remote, store: Store.memory() })
const session = await phone.session.create({ id: 'main' })
const other = await laptop.session.create({ id: 'main' })

// The prompt's event names each file by its digest.
const shown = new Promise<string>((resolve) => {
  other.on('events', (events) => {
    for (const event of events)
      if (event.type === 'input.accepted') resolve(event.payload.attachments![0]!.sha256)
  })
})

// The phone keeps the file with the prompt, also offline, and sends it ahead of the prompt.
const data = await Fs.readFile(process.argv[2]!, 'base64')
const attachments = [{ data, mediaType: 'image/png' }] as const
const request = await session.send({ attachments, prompt: 'What is in this file?' })

const file = await other.file({ sha256: await shown })
process.stdout.write(`${Buffer.from(file ?? '', 'base64').length} bytes\n`)
process.stdout.write(`${(await session.wait(request)).result?.ok?.message}\n`)

await phone.dispose()
await laptop.dispose()
