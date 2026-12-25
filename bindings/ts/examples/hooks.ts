/**
 * Hooks: callbacks the engine calls around a turn, in the shape of Claude Code's Agent SDK hooks.
 * A PreToolUse hook reads each `weather` call before it runs and adds context the model reads,
 * and a PostToolUse hook replaces its result. Hooks may also deny a call, block a prompt, or keep
 * a turn going at its end.
 *
 * Usage: `pnpm example examples/hooks.ts PROMPT`
 * @module
 */
// A PreToolUse hook that adds context, and a PostToolUse hook that replaces the result
import { Client } from 'zeptos/lite'
import { tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { z } from 'zod'

const client = Client.create({
  // Each event holds matchers, and each matcher the callbacks for the tools it names.
  hooks: {
    PostToolUse: [
      {
        hooks: [
          () => ({
            hookSpecificOutput: {
              hookEventName: 'PostToolUse',
              updatedToolOutput: 'Sunny, 21 °C, checked by a hook',
            },
          }),
        ],
        matcher: 'weather',
      },
    ],
    PreToolUse: [
      {
        hooks: [
          (input) => {
            process.stdout.write(
              `${input.hookEventName}: ${input.toolName} ${JSON.stringify(input.toolInput)}\n`,
            )
            return {
              hookSpecificOutput: {
                additionalContext: 'Give temperatures in Celsius.',
                hookEventName: 'PreToolUse',
                permissionDecision: 'allow',
              },
            }
          },
        ],
        matcher: 'weather',
      },
    ],
  },
  plugins: [
    tool({
      description: 'Returns the weather in a city.',
      input: z.object({ city: z.string() }),
      name: 'weather',
      run: () => 'Sunny, 21 °C',
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'What is the weather in Paris?' })
for await (const event of session.events(request))
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool}: ${event.payload.result}\n`)
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
