/**
 * An agent with only a game's music actions: `codeMode()` turns on Code Mode without a
 * workspace, and each `tool()` namespace offers actions that a cell calls as
 * `tools.music.track(input)` and `tools.mixer.sidechain(input)`. The model reads each action's
 * Zod schema as JSON Schema, and each call validates its input before `run`. Prints each action
 * the host runs, then the answer.
 *
 * Usage: `pnpm example examples/music.ts PROMPT`
 * @module
 */
// A codex session that makes music through the game's actions, from a JavaScript cell.
import { Client } from 'zeptos/lite'
import { codeMode, tool } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'

// `zeptos/lite` adds no workspace, so a cell reaches only the game's actions.
const client = Client.create({
  plugins: [
    codeMode(),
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
    tool({
      actions: {
        sidechain: {
          description: 'Ducks the bass under another track.',
          input: z.object({ amount: z.number().min(0).max(1), source: z.string() }),
          run: (input, context) => {
            // A room can commit the edit and its receipt under this key in one transaction.
            if (!context.operationId) throw new Error('This edit requires a cell.')
            process.stdout.write(`sidechain ${input.source} ${input.amount}\n`)
            return 'ducked'
          },
        },
      },
      name: 'mixer',
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

const session = await client.session.create({
  harness: 'codex',
  model: 'custom-gpt',
  resourceId: 'room/42/v1',
  system: 'You make music with the player.',
})

const prompt = process.argv[2] ?? 'make the bass follow the kick'
const finished = await session.wait(await session.send({ prompt }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
