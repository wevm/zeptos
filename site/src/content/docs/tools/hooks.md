# Hooks

`hooks` takes Claude Code's hook callbacks for `PreToolUse`, `PostToolUse`, `UserPromptSubmit`, `Stop`, and `SessionStart`, on every harness. A matcher names the tool as the harness does, such as `Bash` on claude and grok, or `exec_command` on codex, generic, and gemini. Each returns Claude Code's hook output, and the strictest decision of the matching hooks wins. A `UserPromptSubmit` hook also answers for a prompt sent with `steer`. A prompt it blocks there reaches no model, and an `input.blocked` event names the request and the reason:

```ts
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
```

A `Stop` block keeps the turn going up to eight times, and calls in a Code Mode cell meet the tool hooks too. After a crash, a hook whose answer was not stored runs again, so its effects must be safe to repeat. Examples: [`hooks.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/hooks.ts), [`hooks.zig`](https://github.com/wevm/zeptos/blob/main/examples/hooks.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/ToolHooks/main.swift).
