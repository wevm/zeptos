/**
 * Asks a client's listeners for each hook operation of its engines. The engine writes Claude Code's
 * hook input and merges the answers of `src/core/hooks`, so this module turns both into the
 * events of `Hook.ts` and back. It asks one listener at a time and stops at the first that ends the
 * round. `bindings/zig/sdk/hooks.zig` does the same for the Zig SDK.
 * @module
 */
import type * as Hook from '../Hook.js'
import type * as Emitter from './Emitter.js'

/** Each event's name on the wire, in the order the engine's settings list them. */
const wireNames = {
  'session.start': 'SessionStart',
  'prompt.submit': 'UserPromptSubmit',
  'tool.call': 'PreToolUse',
  'tool.result': 'PostToolUse',
  'turn.end': 'Stop',
} as const satisfies Record<Hook.Event, string>

const events = Object.keys(wireNames) as readonly Hook.Event[]

/** The fields each event's answer may hold. */
const fields: Record<Hook.Event, readonly (keyof Answer)[]> = {
  'session.start': ['context'],
  'prompt.submit': ['context', 'deny'],
  'tool.call': ['context', 'decision', 'deny', 'input'],
  'tool.result': ['context', 'result'],
  'turn.end': ['continue'],
}

/** What the model reads when a guard broke. The error itself goes to the client's listeners. */
const broken = 'A `tool.call` listener of the application failed, so this call did not run.'

/** The hook input as the engine writes it, in Claude Code's field names. */
type Wire = {
  hook_event_name: (typeof wireNames)[Hook.Event]
  last_assistant_message?: string
  prompt?: string
  source?: 'resume' | 'startup'
  stop_hook_active?: boolean
  tool_input?: unknown
  tool_name?: string
  tool_response?: unknown
  tool_use_id?: string
}

/** Any event's answer, whose fields the event's type limits. */
type Answer = {
  context?: string | undefined
  continue?: string | undefined
  decision?: 'allow' | 'ask' | undefined
  deny?: string | undefined
  input?: Record<string, unknown> | undefined
  result?: string | undefined
}

/** The listeners of one client, which its sessions share. */
export type Hooks = {
  /** Tells each watching engine the events that have listeners, when they changed. */
  changed(): void
  /** Asks the listeners of one hook operation, and returns their answers as a JSON array. */
  run(options: Hooks.RunOptions): Promise<string>
  /** Calls `told` with the events that have listeners, now if any and at each change. */
  watch(options: Hooks.WatchOptions): () => void
}

/** Types of {@link Hooks}. */
export declare namespace Hooks {
  type RunOptions = {
    /** The agent that asks, absent for the lead. */
    agentId?: number | undefined
    /** The hook operation's payload, Claude Code's hook input. */
    payload: string
    /** The session that asks, or whose agent asks. */
    sessionId: string
    /** Aborts when the engine no longer waits for the answer. */
    signal: AbortSignal
  }

  type WatchOptions = {
    /** Whether the engine runs an agent, which asks about its tools alone. */
    agent: boolean
    /** Receives the events' names on the wire. */
    told: (names: readonly string[]) => void
  }
}

/** Creates the hooks of a client. */
export function create(options: create.Options): Hooks {
  const { fail, listeners, timeoutMs } = options
  const watching = new Set<() => void>()

  return {
    changed() {
      for (const tell of watching) tell()
    },

    async run(runOptions) {
      const { agentId, payload, sessionId, signal } = runOptions
      const wire = JSON.parse(payload) as Wire
      const event = events.find((name) => wireNames[name] === wire.hook_event_name)!
      const origin = { ...(agentId === undefined ? {} : { agentId }), sessionId }
      let input = wire.tool_input
      let result = wire.tool_response

      const answers: Answer[] = []
      for (const take of listeners(event)) {
        const listener = take() as ((value: unknown) => unknown) | undefined
        if (!listener) continue
        const outcome = await ask({
          event,
          listener,
          signal,
          timeoutMs,
          // A listener that writes to its event must not change what the next one reads.
          value: structuredClone({ ...origin, ...toEvent(event, { ...wire, input, result }) }),
        })
        if (signal.aborted) return '[]'
        if ('error' in outcome) {
          fail({ error: outcome.error, event })
          if (event !== 'tool.call') continue
          answers.push({ deny: broken })
          break
        }
        const { answer } = outcome
        // The engine takes the first input and the first result, and the last one counts here.
        if (answer.input !== undefined) {
          input = answer.input
          for (const earlier of answers) delete earlier.input
        }
        if (answer.result !== undefined) {
          result = answer.result
          for (const earlier of answers) delete earlier.result
        }
        answers.push(answer)
        if (answer.deny !== undefined || answer.continue !== undefined) break
      }
      return JSON.stringify(answers.map((answer) => toWire(event, answer)))
    },

    watch(watchOptions) {
      const { agent, told } = watchOptions
      let last = ''
      const tell = () => {
        const names = events
          .filter((name) => (!agent || name.startsWith('tool.')) && listeners(name).length > 0)
          .map((name) => wireNames[name])
        if (names.join() === last) return
        last = names.join()
        told(names)
      }
      watching.add(tell)
      tell()
      return () => void watching.delete(tell)
    },
  }
}

/** Types of {@link create}. */
export declare namespace create {
  type Options = {
    /** Receives what a listener threw. */
    fail: (failure: { error: unknown; event: Hook.Event }) => void
    /** The listeners of an event, in order. */
    listeners: (
      event: Hook.Event,
    ) => readonly (() => Emitter.Listener<never, unknown> | undefined)[]
    /** The milliseconds a listener may take. */
    timeoutMs: number
  }
}

/** Asks one listener, and returns a copy of its answer or why it failed. */
async function ask(options: ask.Options): Promise<{ answer: Answer } | { error: unknown }> {
  const { event, listener, signal, timeoutMs, value } = options
  const asking = new AbortController()
  const abort = () => asking.abort()
  signal.addEventListener('abort', abort, { once: true })
  let timer: ReturnType<typeof setTimeout> | undefined
  const ended = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      const error = new Error(`A \`${event}\` listener gave no answer within ${timeoutMs} ms.`)
      error.name = 'TimeoutError'
      reject(error)
      abort()
    }, timeoutMs)
    asking.signal.addEventListener('abort', () => reject(new Error('The turn stopped waiting.')))
  })
  try {
    const answer = await Promise.race([
      Promise.resolve().then(() => listener({ ...value, signal: asking.signal })),
      ended,
    ])
    return { answer: checked(event, answer) }
  } catch (error) {
    return { error }
  } finally {
    clearTimeout(timer)
    signal.removeEventListener('abort', abort)
  }
}

declare namespace ask {
  type Options = {
    event: Hook.Event
    listener: (value: unknown) => unknown
    signal: AbortSignal
    timeoutMs: number
    value: object
  }
}

/**
 * A copy of `answer` without its undefined fields. Throws a `TypeError` for one that `event` does
 * not take, since a guard written in JavaScript must not approve a call by a misspelled answer.
 */
function checked(event: Hook.Event, answer: unknown): Answer {
  if (answer === undefined || answer === null) return {}
  if (typeof answer !== 'object') throw new TypeError(`A listener returned ${typeof answer}.`)
  // JSON drops the entries of a map and a field that holds a function, so both would read as no
  // answer.
  const kind = Object.prototype.toString.call(answer).slice('[object '.length, -1)
  if (kind !== 'Object') throw new TypeError(`A listener returned ${kind}.`)
  const given = Object.entries(answer).filter((entry) => entry[1] !== undefined)
  const copy = JSON.parse(JSON.stringify(Object.fromEntries(given))) as Record<string, unknown>
  for (const [key] of given) {
    const value = copy[key]
    const valid = (() => {
      if (!(fields[event] as readonly string[]).includes(key)) return false
      if (key === 'decision') return value === 'allow' || value === 'ask'
      if (key === 'input')
        return typeof value === 'object' && value !== null && !Array.isArray(value)
      return typeof value === 'string'
    })()
    if (!valid) throw new TypeError(`A listener returned an invalid \`${key}\`.`)
  }
  return copy as Answer
}

/** What a listener of `event` reads, without its origin and signal. */
function toEvent(event: Hook.Event, wire: Wire & { input: unknown; result: unknown }): object {
  if (event === 'session.start') return { source: wire.source ?? 'startup' }
  if (event === 'prompt.submit') return { prompt: wire.prompt ?? '' }
  if (event === 'turn.end')
    return {
      continued: wire.stop_hook_active ?? false,
      message: wire.last_assistant_message ?? '',
    }
  const tool = wire.tool_name ?? ''
  const command = commandOf(tool, wire.input)
  return {
    callId: wire.tool_use_id ?? '',
    ...(command === undefined ? {} : { command }),
    input: wire.input,
    ...(event === 'tool.result' ? { result: wire.result } : {}),
    tool,
  }
}

/** The command line in `input` when `tool` is a harness's shell tool. */
function commandOf(tool: string, input: unknown): string | undefined {
  const field = { Bash: 'command', exec_command: 'cmd' }[tool]
  if (field === undefined || typeof input !== 'object' || input === null) return undefined
  const command = (input as Record<string, unknown>)[field]
  return typeof command === 'string' ? command : undefined
}

/** `answer` as Claude Code's hook output, which the engine merges. */
function toWire(event: Hook.Event, answer: Answer): object {
  const output = { additionalContext: answer.context, hookEventName: wireNames[event] }
  if (event === 'turn.end')
    return answer.continue === undefined ? {} : { decision: 'block', reason: answer.continue }
  if (event === 'tool.call')
    return {
      hookSpecificOutput: {
        ...output,
        permissionDecision: answer.deny === undefined ? answer.decision : 'deny',
        permissionDecisionReason: answer.deny,
        updatedInput: answer.input,
      },
    }
  return {
    ...(answer.deny === undefined ? {} : { decision: 'block', reason: answer.deny }),
    hookSpecificOutput: { ...output, updatedToolOutput: answer.result },
  }
}
