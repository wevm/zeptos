/**
 * A sandbox image: `sandbox({ image })` gives every Code Mode cell the globals of Zembed's
 * `Image.build`, here a `room` whose `track` calls the game's `music` action. The cell also
 * writes the pattern with `tools.fs`, counts it in Python, and prints both files with the shell,
 * all in the session's sandbox. Prints each action the host runs, then the answer.
 *
 * Usage: `pnpm example examples/image.ts PROMPT`
 * @module
 */
// A codex session whose cells start with the game's `room` from a sandbox image.
import { Client } from 'zeptos/lite'
import { codeMode, sandbox, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { Image } from 'zembed'
import { z } from 'zod'

// Setup runs once, and each cell restores its globals, which call the host's actions.
const image = await Image.build({
  scripts: ['globalThis.room = { track: (player, name) => tools.music.track({ player, name }) }'],
})

const client = Client.create({
  plugins: [
    codeMode(),
    sandbox({ image }),
    tool({
      actions: {
        track: {
          description: "Returns a player's track pattern.",
          input: z.object({ name: z.string(), player: z.string() }),
          run: (input) => {
            process.stdout.write(`track ${input.player} ${input.name}\n`)
            return 'x...x...'
          },
        },
      },
      name: 'music',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  harness: 'codex',
  model: 'custom-gpt',
  system: 'You make music with the player.',
})

const prompt = process.argv[2] ?? 'make the bass follow the kick'
const finished = await session.wait(await session.send({ prompt }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
