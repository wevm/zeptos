/**
 * Hooks: callbacks the engine calls at points of a turn, which may block an action, rewrite a tool
 * call's input or output, or add context the model reads. The shape is Claude Code's Agent SDK
 * `hooks` option: each event holds matchers, and each matcher holds callbacks that return Claude
 * Code's hook output. The claude harness serves them. `src/sdk/hooks.zig` mirrors this module, and
 * its callbacks return at once with no `signal`, since the Zig session performs one operation at a
 * time.
 *
 * When the process ends before the session stores an answer, a resumed turn runs the callback again,
 * so its own effects must be safe to repeat.
 * @module
 */

/** Each event's matchers, in the order they run, keyed by Claude Code's event name. */
export type Hooks = {
  /**
   * After a tool call ran without an error. Blocks, which the model reads beside the result,
   * replaces its output, or adds context. It can run twice about one call after a crash, and
   * `toolUseId` names the call it already handled.
   */
  PostToolUse?: readonly Matcher<'PostToolUse'>[] | undefined
  /**
   * Before a tool call runs, in its permit's place. Allows, asks, denies, rewrites its input, or
   * adds context. Calls nested in a Code Mode cell come here too.
   */
  PreToolUse?: readonly Matcher<'PreToolUse'>[] | undefined
  /** Once a session, before its first turn's first model call. Adds context. */
  SessionStart?: readonly Matcher<'SessionStart'>[] | undefined
  /**
   * When the model ends its turn. A block sends the reason to the model and keeps the turn going,
   * up to eight times a turn.
   */
  Stop?: readonly Matcher<'Stop'>[] | undefined
  /**
   * Before a model reads a prompt. Blocks the turn it would start, or drops a prompt sent with
   * `steer`, or adds context.
   */
  UserPromptSubmit?: readonly Matcher<'UserPromptSubmit'>[] | undefined
}

/** An event a hook can answer. */
export type Event = keyof Hooks

/** Callbacks that run for the event when `matcher` matches. */
export type Matcher<event extends Event = Event> = {
  /** The callbacks, in order. */
  hooks: readonly Callback<event>[]
  /**
   * The tool names, or SessionStart's sources, the callbacks run for, separated by `|`. Claude
   * Code also reads a regular expression, which zeptos does not.
   * @default '*', which matches any
   */
  matcher?: string | undefined
}

/**
 * Returns the hook's output, or nothing to add nothing. A callback that throws adds nothing, as a
 * Claude Code callback that throws.
 */
export type Callback<event extends Event = Event> = (
  input: Input<event>,
  options: Callback.Options,
) => Output | undefined | Promise<Output | undefined>

export declare namespace Callback {
  /** What a callback receives beside its input. */
  type Options = {
    /** Aborts when the engine no longer waits for the answer, such as after a cancel. */
    signal: AbortSignal
  }
}

/** What a hook reads for each event: Claude Code's hook input, in camelCase. */
export type Input<event extends Event = Event> = Inputs[event]

/** The input of every event, by its name. */
export type Inputs = {
  /** After a tool call ran. */
  PostToolUse: ToolInput<'PostToolUse'> & {
    /** The result: its text, or a cell's output object. */
    toolResponse: unknown
  }
  /** Before a tool call runs. */
  PreToolUse: ToolInput<'PreToolUse'>
  /** Once a session. */
  SessionStart: {
    /** The event's name. */
    hookEventName: 'SessionStart'
    /** `resume` for a session restored from its store. */
    source: 'resume' | 'startup'
  }
  /** When the model ends its turn. */
  Stop: {
    /** The event's name. */
    hookEventName: 'Stop'
    /** The text of the model's last reply. */
    lastAssistantMessage: string
    /** Whether a Stop hook already kept this turn going. */
    stopHookActive: boolean
  }
  /** Before a turn's first model call. */
  UserPromptSubmit: {
    /** The event's name. */
    hookEventName: 'UserPromptSubmit'
    /** The prompt. */
    prompt: string
  }
}

/** The input of a tool event. */
export type ToolInput<event extends 'PostToolUse' | 'PreToolUse'> = {
  /** The event's name. */
  hookEventName: event
  /** The tool's input. PostToolUse reads the input the call ran with. */
  toolInput: unknown
  /** The tool's name. */
  toolName: string
  /** The model's id for the call. */
  toolUseId: string
}

/** A hook's output, Claude Code's `HookJSONOutput`. An empty object adds nothing. */
export type Output = {
  /** `block` denies the action. `approve` allows a tool call. */
  decision?: 'approve' | 'block' | undefined
  /** The fields that belong to the event this output answers. */
  hookSpecificOutput?: SpecificOutput | undefined
  /** Why the action is blocked, which the model reads. */
  reason?: string | undefined
}

/** The fields of an output that belong to one event. */
export type SpecificOutput = {
  /** Context the model reads with the event. */
  additionalContext?: string | undefined
  /** The event this output answers. Another event's name fails the hook. */
  hookEventName: Event
  /** PreToolUse: overrides `decision`. */
  permissionDecision?: 'allow' | 'ask' | 'deny' | undefined
  /** PreToolUse: why, which the model reads on a deny. */
  permissionDecisionReason?: string | undefined
  /** PreToolUse: the input the call runs with instead. */
  updatedInput?: Record<string, unknown> | undefined
  /** PostToolUse: the result text the model reads instead. */
  updatedToolOutput?: string | undefined
}
