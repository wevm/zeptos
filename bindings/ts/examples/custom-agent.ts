/**
 * An agent for one application: the host's system prompt and the host's tools, and none of the
 * harness's. Without a workspace the codex harness offers no `exec_command` or `apply_patch` and
 * describes no machine, and the `codeMode()` plugin still gives the model `exec`, whose cells call
 * only `tools.set_tempo`. A voice in front of the session speaks to the player with the host's
 * instructions. Prints each `set_tempo` call the host runs, each tool call's status, the answer,
 * and the voice's instructions.
 *
 * Usage: `pnpm example examples/custom-agent.ts PROMPT`
 * @module
 */
// A music agent whose only tool sets the song's tempo, called from a JavaScript cell.
import { Client } from 'zeptos/lite'
import { codeMode, tool, voice } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'
import { z } from 'zod'
import { gptLive } from 'zeptos/voices'

// `zeptos/lite` adds no workspace, so the model sees only the host's tools.
const client = Client.create({
  plugins: [
    codeMode(),
    tool({
      description: "Sets the song's tempo.",
      input: z.object({ bpm: z.number() }),
      name: 'set_tempo',
      // A real host would change the song.
      run: (input) => {
        process.stdout.write(`set_tempo ${input.bpm}\n`)
        return 'The tempo is now 124 BPM.'
      },
    }),
    // Each voice talks to the player, in place of zeptos's coding-agent instructions.
    voice({
      instructions: 'You talk to a player about their song. Delegate every change to the song.',
      provider: gptLive(),
    }),
  ],
  providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
})

// The host's system prompt replaces Codex CLI's coding prompt.
const session = await client.session.create({
  harness: 'codex',
  model: 'custom-gpt',
  system: "You compose music for a game. Call the host's tools to change the song.",
})

session.on('events', (events) => {
  for (const event of events)
    if (event.type === 'tool.result')
      process.stdout.write(`${event.payload.tool} ${event.payload.status}\n`)
})

const prompt = process.argv[2] ?? 'Make it faster.'
const finished = await session.wait(await session.send({ prompt }))
process.stdout.write(`${finished.result?.ok?.message}\n`)

// A voice the player talks to, which `live.connect` would open with the client's openai provider.
const live = await session.voice.create()
process.stdout.write(`voice: ${String(live.config.instructions)}\n`)

await client.dispose()
