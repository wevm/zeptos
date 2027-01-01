/**
 * Hook listeners: functions that a client asks at five points of a turn, on every harness. A
 * listener returns what should change, or nothing when it has no opinion. `client.on` adds one.
 *
 * Listeners of an event run one at a time, in the order the client added them. Each reads a tool's
 * input as the ones before it changed it, and the first `deny` ends the round. A listener added
 * during a turn answers from the next event on.
 *
 * When the process ends before the session stores an answer, a resumed turn asks again, so a
 * listener's own effects must be safe to repeat. `bindings/zig/sdk/hooks.zig` mirrors this module.
 * @module
 */

/** What each event's listener reads, by the event's name. */
export type Events = {
  /**
   * Before a model reads a prompt, also one sent with `steer` or by an agent. Asked for the lead
   * only.
   */
  'prompt.submit': Origin & {
    /** The prompt. */
    prompt: string
  }
  /** Before the first prompt after a session opens. Asked for the lead only. */
  'session.start': Origin & {
    /** `resume` for a session restored from its store. */
    source: 'resume' | 'startup'
  }
  /** Before a tool call runs, in its permit's place, also one from a Code Mode cell. */
  'tool.call': ToolCall
  /** After a tool call ran without an error. */
  'tool.result': ToolCall & {
    /** The result: its text, or a cell's output object. */
    result: unknown
  }
  /** When the model would end its turn. Asked for the lead only. */
  'turn.end': Origin & {
    /** Whether a listener already kept this turn going. */
    continued: boolean
    /** The text of the model's last reply. */
    message: string
  }
}

/** An event a listener can answer. */
export type Event = keyof Events

/** What each event's listener may return, by the event's name. */
export type Answers = {
  /** Adds context, or blocks the prompt with a reason. */
  'prompt.submit': Context | Deny
  /** Adds context. */
  'session.start': Context
  /** Denies the call, or decides on it, rewrites its input, and adds context. */
  'tool.call':
    | (Context &
        Deny & {
          /** A denied call takes no decision. */
          decision?: undefined
          /** A denied call takes no input. */
          input?: undefined
        })
    | (Context & {
        /** `allow` skips the permit, and `ask` asks for it. */
        decision?: 'allow' | 'ask' | undefined
        /** A call with an input or a decision is not denied. */
        deny?: undefined
        /** The input the call runs with instead. */
        input?: Record<string, unknown> | undefined
      })
  /** Replaces the result the model reads, and adds context. */
  'tool.result': Context & {
    /** The text the model reads instead of the result. */
    result?: string | undefined
  }
  /** Keeps the turn going, up to eight times a turn. */
  'turn.end': {
    /** What the model reads as the reason to go on. */
    continue: string
  }
}

/**
 * Answers one event, or returns nothing. When a `tool.call` listener throws or misses
 * `deadlines.hookMs`, the call is denied, since a broken guard must not approve. In the other
 * events a failure adds nothing. The client's `error` listeners read each failure.
 */
export type Listener<event extends Event = Event> = (event: Events[event]) => Results[event]

/** A listener's answer, or nothing. `void` lets a listener without a `return` compile. */
export type Answer<event extends Event = Event> = Answers[event] | undefined | void

/** What each event's listener may return, with nothing and promises, by the event's name. */
export type Results = { [event in Event]: Answer<event> | Promise<Answer<event>> }

/** The session that asks. */
export type Origin = {
  /** The id in `session.child` of the agent that asks. Absent for the lead. */
  agentId?: number | undefined
  /** The id of the session, also when one of its agents asks. */
  sessionId: string
  /** Aborts when the engine no longer waits for the answer, such as after a cancel. */
  signal: AbortSignal
}

/** A tool call. */
export type ToolCall = Origin & {
  /** The model's id for the call. After a crash it names a call that was already asked about. */
  callId: string
  /** The command line of a shell tool, whatever the harness calls the tool. */
  command?: string | undefined
  /** The tool's input. `tool.result` reads the input the call ran with. */
  input: unknown
  /** The tool's name on the session's harness, such as `Bash` or `exec_command`. */
  tool: string
}

/** Text that the model reads with the event. */
export type Context = {
  /** The text. */
  context?: string | undefined
}

/** A refusal. */
export type Deny = {
  /** Why, which the model reads for a call, and the caller for a prompt. */
  deny: string
}
