/**
 * Agent events: what the engine publishes while a request runs, and the lifecycle of a request
 * that waits in the queue. The engine writes them in the event wire format (`protocol_version`
 * 1, `src/core/events.zig`), which the store keeps as written. {@link fromWire} converts one to
 * the camelCase {@link Event} that listeners receive. Payloads carry the fields the engine fills.
 * `queued`, `running` and `result` carry the fields of the log records of the same names.
 * @module
 */

/** One event the session published, discriminated by `type`. */
export type Event = {
  [type in keyof Payloads]: {
    /**
     * When the session published the event, in milliseconds since the Unix epoch by the clock of
     * the process that ran it. Absent for an event stored before events carried a time, and for a
     * live delta from another process.
     */
    at?: number | undefined
    /** The event's fields, which depend on `type`. */
    payload: Payloads[type]
    /** The request the event belongs to. */
    requestId: string
    /**
     * The event's position in the session's log, from 0. A delta delivered live by the `stream()`
     * plugin has seq 0 and is not in the log.
     */
    seq: number
    type: type
  }
}[keyof Payloads]

/** The payload of each event type. */
export type Payloads = {
  /** A piece of assistant text as the model writes it, with `stream()`. */
  'assistant.delta': Text
  /** The whole text of one assistant message. */
  'assistant.message': Text
  /** The session accepted a prompt into the request. */
  'input.accepted': {
    /** The files sent with the prompt, without their bytes. Absent when it has none. */
    attachments?:
      | readonly {
          mediaType: string
          name: string
          /** The SHA-256 of the file's bytes, in lowercase hex. */
          sha256: string
        }[]
      | undefined
    /** The prompt's text. */
    input: string
    /** `prompt` for the request's own prompt, `steer` for a request steered into it. */
    kind: 'prompt' | 'steer'
    /** The metadata sent with the prompt, which the model never reads. Absent when it has none. */
    meta?: Readonly<Record<string, unknown>> | undefined
    /** The request a steered prompt came from. */
    requestId?: string | undefined
    sessionId: string
  }
  /**
   * A `prompt.submit` listener blocked a prompt that was steered into the request. No model reads
   * it, and the request goes on without it.
   */
  'input.blocked': {
    /** The listener's reason, or empty. */
    reason: string
    /** The request the blocked prompt came from. */
    requestId: string
  }
  /** A failed attempt of a model call is sent again after `delayNs`. */
  'model.attempt.retrying': {
    /** The attempt that failed, from 1. */
    attempt: number
    /** How long the session waits before the next attempt, in nanoseconds. */
    delayNs: number
    /** The failure's text. */
    error: string
    /** What failed, such as `http_server`, or `offline` for a machine without a network. */
    errorClass: string
    maxAttempts: number
    /** Which model call of the request failed, from 0. */
    modelCallIndex: number
    /** The next attempt, or `attempt` again when the request never left the machine. */
    nextAttempt: number
    /** Whether the server asked for the wait with `retry-after-ms` or `retry-after`. */
    serverRequestedDelay: boolean
    throttled: boolean
  }
  /** A summary replaced the older history. */
  'model.compaction.completed': {
    /** The model call the summary went before: 0 before the request's first. */
    afterModelCallIndex: number
    /** The summary call's tokens. */
    usage: CompactionUsage
  }
  /** The summary call failed or was cancelled, which ends the request with history as it was. */
  'model.compaction.failed': {
    afterModelCallIndex: number
    /** The failure's text. */
    error: string
  }
  /** The estimate of the next request reached the limit, so a summary call goes out first. */
  'model.compaction.started': {
    /** The estimate of the next request, in tokens. */
    activeContextTokens: number
    afterModelCallIndex: number
    /** The estimate at which compaction is due, in tokens. */
    autoCompactTokenLimit: number
  }
  /** The request waits behind the running one. */
  queued: Record<string, never>
  /**
   * A queued request ended without running: cancelled, or with `steered` moved into the running
   * request.
   */
  result: { cancelled: true; status: 'cancelled'; steered?: true | undefined }
  /**
   * `output` is the structured output, when the session set `outputSchema` and the model gave one.
   */
  'run.completed': { model: string; output?: unknown; status: 'completed'; usage: Usage }
  /** The request failed or was cancelled. */
  'run.failed': {
    /**
     * The failure. `code` types one a host acts on: `model_calls` for a turn past
     * `limits.modelCalls`, and `crashes` for one that stopped its process 6 times in a row.
     */
    error: { code?: 'crashes' | 'model_calls' | undefined; message: string }
    model: string
    status: 'cancelled' | 'failed'
  }
  /** The request started on `model`. */
  'run.started': { model: string }
  /** The running request read a steered prompt into its next model call. */
  'run.steered': {
    /** The steered prompt's length in bytes. */
    instructionBytes: number
    /** The request the prompt came from. */
    messageId: string
    /** The request's steers so far, from 1. */
    steerIndex: number
  }
  /**
   * The request stopped at a safe point after `yield`, before model call `modelCallIndex`, and
   * stays open. A session created on the same store sends that call.
   */
  'run.yielded': {
    /** The model call the request stopped before, from 0. */
    modelCallIndex: number
  }
  /** The queued request starts. */
  running: Record<string, never>
  /** The model called a tool. */
  'tool.call': {
    /** The input the model wrote, unchanged. */
    arguments: unknown
    callId: string
    modelCallIndex: number
    /**
     * The `exec` call whose cell made this call (the session's `nestedEvents`). Absent for a call
     * the model made itself.
     */
    parentCallId?: string | undefined
    tool: string
  }
  /** A piece of a tool call's input as the model writes it, with `stream({ toolInput: true })`. */
  'tool.input.delta': {
    callId: string
    /** Which model call of the request wrote the input, from 0. */
    modelCallIndex: number
    /** The piece of the input's JSON text. */
    text: string
    tool: string
  }
  /** A tool call ended with the text the model reads. */
  'tool.result': {
    callId: string
    /** As the `parentCallId` of the call's `tool.call`. */
    parentCallId?: string | undefined
    /** The text the model reads. */
    result: string
    status: 'cancelled' | 'completed' | 'failed'
    tool: string
  }
}

/** Assistant text: a delta as the model writes it, or the whole message. */
export type Text = {
  /** The output item's id. The engine writes null. */
  itemId: string | null
  /** Which model call of the request wrote the text, from 0. */
  modelCallIndex: number
  /** The message's phase. The engine writes null. */
  phase: string | null
  /** The text. */
  text: string
}

/** A summary call's tokens, in the Messages API's terms. */
export type CompactionUsage = {
  /** Input tokens written to the prompt cache. */
  cacheCreationInputTokens: number
  /** Input tokens read from the prompt cache. */
  cacheReadInputTokens: number
  /** Input tokens outside the prompt cache. */
  inputTokens: number
  /** Output tokens. */
  outputTokens: number
}

/** A request's token usage. */
export type Usage = {
  /**
   * The request's model calls at the provider's list price, in dollars. Left out when the price
   * is unknown or a subscription pays.
   */
  costUsd?: number | undefined
  /** Input tokens. */
  inputTokens: number
  /** Output tokens. */
  outputTokens: number
}

/** An event as the engine writes it and the store keeps it, in the wire's field order. */
export type Wire = {
  /** The wire format's version. */
  protocol_version: 1
  /** The request the event belongs to. */
  request_id: string
  /** The event's position in the session's log, from 0. */
  seq: number
  /** The event type. */
  type: Event['type']
  /** The event's fields, in snake_case. */
  payload: Readonly<Record<string, unknown>>
  /** When the host published the event, in milliseconds. The engine reads no clock. */
  at?: number | undefined
}

/** The payload keys the engine writes. */
type WireKey =
  | 'active_context_tokens'
  | 'after_model_call_index'
  | 'arguments'
  | 'attachments'
  | 'attempt'
  | 'auto_compact_token_limit'
  | 'call_id'
  | 'delay_ns'
  | 'error'
  | 'error_class'
  | 'input'
  | 'instruction_bytes'
  | 'item_id'
  | 'kind'
  | 'max_attempts'
  | 'message_id'
  | 'meta'
  | 'model'
  | 'model_call_index'
  | 'next_attempt'
  | 'output'
  | 'parent_call_id'
  | 'phase'
  | 'reason'
  | 'request_id'
  | 'result'
  | 'server_requested_delay'
  | 'session_id'
  | 'status'
  | 'steer_index'
  | 'steered'
  | 'text'
  | 'throttled'
  | 'tool'
  | 'usage'

/**
 * Returns the {@link Event} of `wire`. Only the engine's own keys are renamed: a tool call's
 * `arguments` reach listeners as the model wrote them.
 *
 * @example
 * ```ts
 * import { Event } from 'zeptos'
 *
 * const event = Event.fromWire(JSON.parse(row))
 * ```
 */
export function fromWire(wire: Wire): Event {
  // Each read takes the type of the field it fills, which the engine's writer guarantees.
  const payload = wire.payload as Record<WireKey, never>
  const base = {
    ...(wire.at === undefined ? {} : { at: wire.at }),
    requestId: wire.request_id,
    seq: wire.seq,
  }

  switch (wire.type) {
    case 'assistant.delta':
    case 'assistant.message':
      return {
        ...base,
        payload: {
          itemId: payload.item_id,
          modelCallIndex: payload.model_call_index,
          phase: payload.phase,
          text: payload.text,
        },
        type: wire.type,
      }
    case 'input.accepted':
      return {
        ...base,
        payload: {
          ...(payload.attachments === undefined
            ? {}
            : {
                attachments: (
                  payload.attachments as readonly {
                    media_type: string
                    name: string
                    sha256: string
                  }[]
                ).map((attachment) => ({
                  mediaType: attachment.media_type,
                  name: attachment.name,
                  sha256: attachment.sha256,
                })),
              }),
          input: payload.input,
          kind: payload.kind,
          ...(payload.meta === undefined ? {} : { meta: payload.meta }),
          ...(payload.request_id === undefined ? {} : { requestId: payload.request_id }),
          sessionId: payload.session_id,
        },
        type: wire.type,
      }
    case 'model.attempt.retrying':
      return {
        ...base,
        payload: {
          attempt: payload.attempt,
          delayNs: payload.delay_ns,
          error: payload.error,
          errorClass: payload.error_class,
          maxAttempts: payload.max_attempts,
          modelCallIndex: payload.model_call_index,
          nextAttempt: payload.next_attempt,
          serverRequestedDelay: payload.server_requested_delay,
          throttled: payload.throttled,
        },
        type: wire.type,
      }
    case 'model.compaction.completed': {
      const usage = payload.usage as Record<
        | 'cache_creation_input_tokens'
        | 'cache_read_input_tokens'
        | 'input_tokens'
        | 'output_tokens',
        never
      >
      return {
        ...base,
        payload: {
          afterModelCallIndex: payload.after_model_call_index,
          usage: {
            cacheCreationInputTokens: usage.cache_creation_input_tokens,
            cacheReadInputTokens: usage.cache_read_input_tokens,
            inputTokens: usage.input_tokens,
            outputTokens: usage.output_tokens,
          },
        },
        type: wire.type,
      }
    }
    case 'model.compaction.failed':
      return {
        ...base,
        payload: { afterModelCallIndex: payload.after_model_call_index, error: payload.error },
        type: wire.type,
      }
    case 'model.compaction.started':
      return {
        ...base,
        payload: {
          activeContextTokens: payload.active_context_tokens,
          afterModelCallIndex: payload.after_model_call_index,
          autoCompactTokenLimit: payload.auto_compact_token_limit,
        },
        type: wire.type,
      }
    case 'run.completed': {
      const usage = payload.usage as Record<'cost_usd' | 'input_tokens' | 'output_tokens', never>
      return {
        ...base,
        payload: {
          model: payload.model,
          ...(payload.output === undefined ? {} : { output: payload.output }),
          status: payload.status,
          usage: {
            ...(usage.cost_usd === undefined ? {} : { costUsd: usage.cost_usd }),
            inputTokens: usage.input_tokens,
            outputTokens: usage.output_tokens,
          },
        },
        type: wire.type,
      }
    }
    case 'run.failed':
      return {
        ...base,
        payload: { error: payload.error, model: payload.model, status: payload.status },
        type: wire.type,
      }
    case 'queued':
    case 'running':
      return { ...base, payload: {}, type: wire.type }
    case 'result':
      return {
        ...base,
        payload: {
          cancelled: true,
          status: 'cancelled',
          ...(payload.steered === undefined ? {} : { steered: payload.steered }),
        },
        type: wire.type,
      }
    case 'input.blocked':
      return {
        ...base,
        payload: { reason: payload.reason, requestId: payload.request_id },
        type: wire.type,
      }
    case 'run.started':
      return { ...base, payload: { model: payload.model }, type: wire.type }
    case 'run.steered':
      return {
        ...base,
        payload: {
          instructionBytes: payload.instruction_bytes,
          messageId: payload.message_id,
          steerIndex: payload.steer_index,
        },
        type: wire.type,
      }
    case 'run.yielded':
      return { ...base, payload: { modelCallIndex: payload.model_call_index }, type: wire.type }
    case 'tool.call':
      return {
        ...base,
        payload: {
          arguments: payload.arguments,
          callId: payload.call_id,
          modelCallIndex: payload.model_call_index,
          ...(payload.parent_call_id === undefined ? {} : { parentCallId: payload.parent_call_id }),
          tool: payload.tool,
        },
        type: wire.type,
      }
    case 'tool.input.delta':
      return {
        ...base,
        payload: {
          callId: payload.call_id,
          modelCallIndex: payload.model_call_index,
          text: payload.text,
          tool: payload.tool,
        },
        type: wire.type,
      }
    case 'tool.result':
      return {
        ...base,
        payload: {
          callId: payload.call_id,
          ...(payload.parent_call_id === undefined ? {} : { parentCallId: payload.parent_call_id }),
          result: payload.result,
          status: payload.status,
          tool: payload.tool,
        },
        type: wire.type,
      }
  }
}
