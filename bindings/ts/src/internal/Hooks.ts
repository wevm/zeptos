/**
 * Runs a client's hooks for one hook operation of the engine: it reads Claude Code's hook input
 * from the payload, runs every matching callback in order, and answers with their outputs as one
 * JSON array, which the engine merges (`src/core/hooks.zig`). `src/sdk/hooks.zig` does the same
 * for the Zig SDK.
 * @module
 */
import type * as Hook from '../Hook.js'

/** The hook input as the engine writes it, in Claude Code's field names. */
type Wire = {
  hook_event_name: Hook.Event
  last_assistant_message?: string
  prompt?: string
  source?: 'resume' | 'startup'
  stop_hook_active?: boolean
  tool_input?: unknown
  tool_name?: string
  tool_response?: unknown
  tool_use_id?: string
}

/** A matcher of any event, whose callbacks take that event's input. */
type AnyMatcher = {
  hooks: readonly ((input: never, options: Hook.Callback.Options) => ReturnType<Hook.Callback>)[]
  matcher?: string | undefined
}

/** The events the client has hooks for, which the engine's settings name. */
export function events(hooks: Hook.Hooks): readonly Hook.Event[] {
  const names = ['SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'Stop'] as const
  return names.filter((name) => (hooks[name]?.length ?? 0) > 0)
}

/**
 * Runs the callbacks of `hooks` that match the operation's `payload`, and returns their outputs as
 * a JSON array. A callback that throws holds `null`, which the engine skips.
 */
export async function run(hooks: Hook.Hooks, options: run.Options): Promise<string> {
  const wire = JSON.parse(options.payload) as Wire
  const event = wire.hook_event_name
  const matchers: readonly AnyMatcher[] = hooks[event] ?? []
  const input = toInput(wire)
  // A tool event matches its tool, SessionStart its source, and other events match always.
  const subject = wire.tool_name ?? wire.source ?? ''

  const outputs: (Hook.Output | null)[] = []
  for (const matcher of matchers) {
    if (subject !== '' && !matches(matcher.matcher ?? '', subject)) continue
    for (const callback of matcher.hooks) {
      const output = await Promise.resolve()
        .then(() => callback(input as never, { signal: options.signal }))
        .then(
          (value) => value ?? {},
          () => null,
        )
      outputs.push(output)
    }
  }
  return JSON.stringify(outputs)
}

export declare namespace run {
  type Options = {
    /** The hook operation's payload, Claude Code's hook input. */
    payload: string
    /** Aborts when the engine no longer waits for the answer. */
    signal: AbortSignal
  }
}

/** `wire` in camelCase, with only the fields its event has. */
function toInput(wire: Wire): Hook.Input {
  const event = wire.hook_event_name
  if (event === 'SessionStart') return { hookEventName: event, source: wire.source ?? 'startup' }
  if (event === 'UserPromptSubmit') return { hookEventName: event, prompt: wire.prompt ?? '' }
  if (event === 'Stop')
    return {
      hookEventName: event,
      lastAssistantMessage: wire.last_assistant_message ?? '',
      stopHookActive: wire.stop_hook_active ?? false,
    }
  const tool = {
    toolInput: wire.tool_input,
    toolName: wire.tool_name ?? '',
    toolUseId: wire.tool_use_id ?? '',
  }
  if (event === 'PreToolUse') return { ...tool, hookEventName: event }
  return { ...tool, hookEventName: event, toolResponse: wire.tool_response }
}

/** Whether `matcher` matches `subject`: empty or `*` matches any, else one of its `|` names. */
function matches(matcher: string, subject: string): boolean {
  if (matcher === '' || matcher === '*') return true
  return matcher.split('|').some((name) => name.trim() === subject)
}
